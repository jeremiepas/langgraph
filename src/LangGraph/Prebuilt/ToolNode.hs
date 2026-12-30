-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The tool node and the tool routing condition.
--
-- The node executes the tool calls of the last assistant message in parallel
-- and returns one tool message per call in call order; the output shape
-- follows the input shape. An unknown tool gives the message
-- @Error: \<name\> is not a valid tool, try one of [\<names\>].@. By default
-- invalid arguments give an error tool message and a raising tool
-- propagates; the error policy may catch everything, use a fixed text, catch
-- listed types, format with a function or catch nothing. @toolsCondition@
-- routes to @tools@ when the last message is an assistant message with tool
-- calls and to @__end__@ otherwise.
--
-- This module holds the execution core: the four input shapes, parallel
-- execution, matching by name, the tool message shape, commands and the
-- output shape, the error policies and the argument injection, and the routing
-- condition.
--
-- Injection removes every injected parameter from the model's arguments, then
-- writes the whole state, a state field or the call identifier under its
-- parameter name; the store and the runtime are not JSON, so a tool reads them
-- from its 'ToolContext'. A tool that declares the store fails when the run
-- has none.
module LangGraph.Prebuilt.ToolNode
  ( ToolNode (..)
  , mkToolNode
  , ToolErrors (..)
  , defaultToolErrors
  , failureText
  , unknownToolText
  , defaultMessagesKey
  , ToolNodeInput (..)
  , InputShape (..)
  , ParsedInput (..)
  , parseToolNodeInput
  , toolsCondition
  , ToolOutput (..)
  , ToolNodeUpdate (..)
  , ToolNodeOutput (..)
  , combineToolOutputs
  , ToolNodeError (..)
  , ToolFailureException (..)
  , injectArguments
  , runToolNode
  ) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Exception
  ( Exception
  , SomeAsyncException
  , SomeException (..)
  , displayException
  , fromException
  , throwIO
  , try
  )
import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (toList)
import Data.List (find)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Text (Text)
import Data.Typeable (typeOf)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as TextEncoding
import Data.Vector qualified as V
import LangChain.Core.Messages (messageFromValue, messageToValue)
import LangChain.Core.Messages.Base (Content (..), baseMessageName, emptyBaseMessage, setMessageName)
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , Role (..)
  , ToolCall (..)
  , messageRole
  , messageToolCallId
  , messageToolCalls
  )
import LangGraph.Prebuilt.Tool
  ( InjectedArg (..)
  , Tool (..)
  , ToolContext (..)
  , ToolFailure (..)
  , ToolResult (..)
  , injectedParam
  )
import LangGraph.Types (Command (..), CommandTarget (..), Runtime (..))

-- | A tool node: the tools it can call, in registration order, and the key
-- under which it reads and writes the messages.
data ToolNode = ToolNode
  { -- | The tools, in registration order.
    toolNodeTools :: [Tool]
  , -- | The key of the messages in a mapping input and output.
    toolNodeMessagesKey :: Text
  , -- | What happens when a tool fails.
    toolNodeErrors :: ToolErrors
  }

-- | The error policy of a tool node.
data ToolErrors
  = -- | Catch every failure and answer with the default message.
    ToolErrorsAll
  | -- | Catch every failure and answer with this fixed text.
    ToolErrorsText Text
  | -- | Catch only the listed failure kinds and answer with the default
    --   message. A raised failure has the kind it carries; invalid arguments
    --   have the kind @ToolInvocationError@.
    ToolErrorsTypes [Text]
  | -- | Catch every failure and turn it into text with this function.
    ToolErrorsHandler (ToolFailure -> Text)
  | -- | Catch nothing: every failure propagates.
    ToolErrorsNone

-- | The default error policy: invalid arguments are reported as an error tool
-- message and a raising tool propagates.
defaultToolErrors :: ToolErrors
defaultToolErrors = ToolErrorsTypes [invocationErrorKind]

-- | The failure kind of arguments that do not fit the tool.
invocationErrorKind :: Text
invocationErrorKind = "ToolInvocationError"

-- | The default message of a failure of a tool of this name called with
-- these arguments.
defaultFailureText :: Text -> Value -> ToolFailure -> Text
defaultFailureText name args failure = case failure of
  ToolInvalidArguments err -> invalidArgumentsText name args err
  ToolRaised kind message -> "Error: " <> kind <> "(" <> message <> ")\n Please fix your mistakes."

-- | The text answering a failure under a policy, or 'Nothing' when the policy
-- lets the failure propagate.
failureText :: ToolErrors -> Text -> Value -> ToolFailure -> Maybe Text
failureText policy name args failure = case policy of
  ToolErrorsAll -> Just (defaultFailureText name args failure)
  ToolErrorsText text -> Just text
  ToolErrorsTypes kinds
    | failureKind failure `elem` kinds -> Just (defaultFailureText name args failure)
    | otherwise -> Nothing
  ToolErrorsHandler handler -> Just (handler failure)
  ToolErrorsNone -> Nothing
  where
    failureKind (ToolInvalidArguments _) = invocationErrorKind
    failureKind (ToolRaised kind _) = kind

-- | The default messages key, @messages@.
defaultMessagesKey :: Text
defaultMessagesKey = "messages"

-- | Build a tool node over a list of tools with the default messages key and
-- the default error policy.
mkToolNode :: [Tool] -> ToolNode
mkToolNode tools =
  ToolNode
    { toolNodeTools = tools
    , toolNodeMessagesKey = defaultMessagesKey
    , toolNodeErrors = defaultToolErrors
    }

-- | The four input shapes of a tool node.
data ToolNodeInput
  = -- | A list of messages.
    InputMessages [Message]
  | -- | A mapping: a JSON object holding the messages under the messages key.
    InputMapping Value
  | -- | The graph state record, given as its JSON object.
    InputState Value
  | -- | A list of tool calls given directly.
    InputToolCalls [ToolCall]
  | -- | Tool calls given directly together with the state they run in, as a
    --   task of the @v2@ agent route receives one call and the state.
    InputToolCallsWithState [ToolCall] Value

-- | Whether the output is a list or a mapping under the messages key.
data InputShape
  = -- | The output is a list.
    ShapeList
  | -- | The output is a mapping under the messages key.
    ShapeMapping
  deriving (Eq, Show)

-- | An input read by the node.
data ParsedInput = ParsedInput
  { -- | The shape the output must take.
    parsedShape :: InputShape
  , -- | The tool calls to run, in call order.
    parsedToolCalls :: [ToolCall]
  , -- | The state handed to injected arguments, when the input has one.
    parsedState :: Maybe Value
  }
  deriving (Eq, Show)

-- | An error of the tool node on its input or on a command.
newtype ToolNodeError = ToolNodeError Text
  deriving (Eq)

instance Show ToolNodeError where
  show (ToolNodeError message) = Text.unpack message

instance Exception ToolNodeError

-- | A tool failure that the error policy did not catch: the tool name, then
-- the failure.
data ToolFailureException = ToolFailureException Text ToolFailure
  deriving (Eq, Show)

instance Exception ToolFailureException

-- | Read the input of the node into its output shape, its tool calls and its
-- state. The tool calls are those of the last assistant message. Input that
-- holds no message, or no assistant message, is an error saying so.
parseToolNodeInput :: Text -> ToolNodeInput -> Either Text ParsedInput
parseToolNodeInput key input = case input of
  InputToolCalls calls -> Right (ParsedInput ShapeMapping calls Nothing)
  InputToolCallsWithState calls state -> Right (ParsedInput ShapeMapping calls (Just state))
  InputMessages messages -> do
    calls <- callsOf messages
    Right (ParsedInput ShapeList calls (Just (Array (V.fromList (map messageToValue messages)))))
  InputMapping value -> fromObject value
  InputState value -> fromObject value
  where
    fromObject value = case value of
      Object object
        | Just (Array items) <- KeyMap.lookup (Key.fromText key) object -> do
            messages <- traverse decode (toList items)
            calls <- callsOf messages
            Right (ParsedInput ShapeMapping calls (Just value))
      _ -> Left "No message found in input"
    decode item = maybe (Left "Invalid message found in input") Right (messageFromValue item)
    callsOf [] = Left "No message found in input"
    callsOf messages =
      case find ((== Assistant) . messageRole) (reverse messages) of
        Nothing -> Left "No AIMessage found in input"
        Just ai -> Right (messageToolCalls ai)

-- | The standard tool routing condition. It reads the last message under the
-- messages key (the state record and a mapping are read alike, a list is the
-- messages themselves) and answers @tools@ when that message is an assistant
-- message with at least one tool call, @__end__@ otherwise. A state with no
-- messages, or a list of tool calls, is an error naming the state.
toolsCondition :: Text -> ToolNodeInput -> Either Text Text
toolsCondition key input = case input of
  InputToolCalls _ -> Left "No messages found in input state to tool_edge: a list of tool calls has no last message"
  InputToolCallsWithState _ _ -> Left "No messages found in input state to tool_edge: a list of tool calls has no last message"
  InputMessages messages -> route messages
  InputMapping value -> fromObject value
  InputState value -> fromObject value
  where
    fromObject value = case value of
      Object object
        | Just (Array items) <- KeyMap.lookup (Key.fromText key) object ->
            maybe (Left "Invalid message found in input state") route (traverse messageFromValue (toList items))
      _ -> Left ("No messages found in input state to tool_edge: " <> Text.pack (show value))
    route [] = Left "No messages found in input state to tool_edge: the state holds no messages"
    route messages = case last messages of
      ai
        | messageRole ai == Assistant && not (null (messageToolCalls ai)) -> Right "tools"
        | otherwise -> Right "__end__"

-- | One result of a tool node: a tool message or a command.
data ToolOutput
  = -- | A tool message.
    ToolOutputMessage Message
  | -- | A command returned by a tool.
    ToolOutputCommand Command
  deriving (Eq, Show)

-- | One update of a mapping output that holds commands.
data ToolNodeUpdate
  = -- | A command, left as it is.
    UpdateCommand Command
  | -- | A tool message wrapped in a mapping under the messages key.
    UpdateMessage Text Message
  deriving (Eq, Show)

-- | The output of a tool node; its shape follows the input shape.
data ToolNodeOutput
  = -- | The results of a list input, in call order.
    OutputList [ToolOutput]
  | -- | The tool messages of a mapping input under the messages key.
    OutputMapping Text [Message]
  | -- | A mapping input whose results include a command: a command stays a
    --   command and a message is wrapped under the messages key.
    OutputUpdates [ToolNodeUpdate]
  deriving (Eq, Show)

-- | Combine the results of the calls into the output of the input shape. A
-- list input gives a list; a mapping input gives a mapping under the messages
-- key, or a list of updates when a result is a command.
combineToolOutputs :: InputShape -> Text -> [ToolOutput] -> ToolNodeOutput
combineToolOutputs shape key outputs = case shape of
  ShapeList -> OutputList outputs
  ShapeMapping
    | any isCommand outputs -> OutputUpdates (map wrap outputs)
    | otherwise -> OutputMapping key [m | ToolOutputMessage m <- outputs]
  where
    isCommand (ToolOutputCommand _) = True
    isCommand _ = False
    wrap (ToolOutputCommand c) = UpdateCommand c
    wrap (ToolOutputMessage m) = UpdateMessage key m

-- | Run the tool calls of the input in parallel and return one result per
-- call in call order. A call is matched to its tool by name. An unknown tool
-- gives an error tool message; invalid arguments give an error tool message;
-- a tool that raises propagates as a 'ToolFailureException'.
runToolNode :: ToolNode -> Runtime -> ToolNodeInput -> IO ToolNodeOutput
runToolNode node runtime input = do
  parsed <- either (throwIO . ToolNodeError) pure (parseToolNodeInput key input)
  results <- mapConcurrently (runCall node runtime (parsedState parsed)) (parsedToolCalls parsed)
  pure (combineToolOutputs (parsedShape parsed) key (concat results))
  where
    key = toolNodeMessagesKey node

-- | Run one call.
runCall :: ToolNode -> Runtime -> Maybe Value -> ToolCall -> IO [ToolOutput]
runCall node runtime state call = case find ((== toolCallName call) . toolName) (toolNodeTools node) of
  Nothing ->
    pure [errorMessage callId (toolCallName call) (unknownToolText (toolCallName call) (map toolName (toolNodeTools node)))]
  Just tool -> do
    let context =
          ToolContext
            { toolContextState = state
            , toolContextStore = runtimeStore runtime
            , toolContextRuntime = runtime
            , toolContextCallId = callId
            }
    injected <- either (throwIO . ToolNodeError) pure (injectArguments tool context (toolCallArgs call))
    -- a tool that throws is a raised failure too: it is answered when the
    -- policy catches its kind, and otherwise the exception itself propagates
    attempt <- try (toolCall tool context injected)
    case attempt of
      Left e
        | isJust (fromException e :: Maybe SomeAsyncException) -> throwIO e
        | Just text <- caught tool (raised e) -> pure [errorMessage callId (toolName tool) text]
        | otherwise -> throwIO (e :: SomeException)
      Right (Left failure) -> case caught tool failure of
        Just text -> pure [errorMessage callId (toolName tool) text]
        Nothing -> throwIO (ToolFailureException (toolName tool) failure)
      Right (Right result) -> case result of
        ToolText text -> pure [successMessage callId (toolName tool) text]
        ToolJson (String text) -> pure [successMessage callId (toolName tool) text]
        ToolJson value -> pure [successMessage callId (toolName tool) (encodeText value)]
        ToolCommand command -> (: []) <$> commandOutput key callId (toolName tool) command
        ToolCommands commands -> traverse (commandOutput key callId (toolName tool)) commands
  where
    key = toolNodeMessagesKey node
    callId = fromMaybe "" (toolCallId call)
    caught tool = failureText (toolNodeErrors node) (toolName tool) (toolCallArgs call)
    -- an exception a tool threw, as the failure its type names
    raised :: SomeException -> ToolFailure
    raised (SomeException e) = ToolRaised (Text.pack (show (typeOf e))) (Text.pack (displayException e))

-- | Fill in the injected arguments of a tool. The injected parameters are first
-- removed from the model's arguments, so a model-supplied value never survives;
-- then the whole state, a state field and the call identifier are written under
-- their parameter names. The store and the runtime are checked but left to the
-- 'ToolContext'. A missing state, state field or store is an error text.
injectArguments :: Tool -> ToolContext -> Value -> Either Text Value
injectArguments tool context args = case toolInjectedArgs tool of
  [] -> Right args
  injected -> do
    inserts <- traverse fill injected
    let base = case args of
          Object o -> foldr (KeyMap.delete . Key.fromText . injectedParam) o injected
          _ -> KeyMap.empty
    Right (Object (foldr (\(k, v) -> KeyMap.insert (Key.fromText k) v) base (concat inserts)))
  where
    name = toolName tool
    fill arg = case arg of
      InjectState p -> case toolContextState context of
        Just state -> Right [(p, state)]
        Nothing -> Left ("Cannot inject state into tool '" <> name <> "': the input has no state.")
      InjectStateField p field -> case toolContextState context of
        Just (Object o) | Just v <- KeyMap.lookup (Key.fromText field) o -> Right [(p, v)]
        _ -> Left ("Cannot inject state field '" <> field <> "' into tool '" <> name <> "': the state has no such field.")
      InjectStore _
        | isNothing (toolContextStore context) ->
            Left ("Cannot inject store into tool '" <> name <> "': no store is configured for the run.")
        | otherwise -> Right []
      InjectRuntime _ -> Right []
      InjectCallId p -> Right [(p, String (toolContextCallId context))]

-- | The content of the unknown tool message: the requested name, then the
-- available names in registration order.
unknownToolText :: Text -> [Text] -> Text
unknownToolText name available =
  "Error: " <> name <> " is not a valid tool, try one of [" <> Text.intercalate ", " available <> "]."

-- | The content of the invalid arguments message.
invalidArgumentsText :: Text -> Value -> Text -> Text
invalidArgumentsText name args err =
  "Error invoking tool '" <> name <> "' with kwargs " <> encodeText args
    <> " with error:\n " <> err <> "\n Please fix the error and try again."

-- | Encode a JSON value as compact text.
encodeText :: Value -> Text
encodeText = TextEncoding.decodeUtf8 . LBS.toStrict . Aeson.encode

-- | A tool message with a given status.
toolMessage :: MessageStatus -> Text -> Text -> Text -> ToolOutput
toolMessage status callId name text =
  ToolOutputMessage
    ( MessageTool
        ToolMessage
          { toolMessageBase = setMessageName (Just name) (emptyBaseMessage (TextContent text))
          , toolMessageCallId = callId
          , toolMessageArtifact = Nothing
          , toolMessageStatus = status
          }
    )

-- | A successful tool message: call identifier, tool name, content.
successMessage :: Text -> Text -> Text -> ToolOutput
successMessage = toolMessage MessageSuccess

-- | An error tool message: call identifier, tool name, content.
errorMessage :: Text -> Text -> Text -> ToolOutput
errorMessage = toolMessage MessageStatusError

-- | Validate a command returned by a tool. A command for the current graph
-- that updates messages must carry exactly one tool message for the call; the
-- name of that message defaults to the tool name. A command for the parent
-- graph is left as it is.
commandOutput :: Text -> Text -> Text -> Command -> IO ToolOutput
commandOutput key callId name command
  | commandGraph command == Just ParentGraph = pure (ToolOutputCommand command)
  | otherwise = case commandUpdate command of
      Just (Object update)
        | Just (Array items) <- KeyMap.lookup (Key.fromText key) update -> do
            messages <- either (throwIO . ToolNodeError) pure (traverse decode (toList items))
            let matching = [m | m <- messages, messageToolCallId m == Just callId]
            if length matching /= 1
              then throwIO (ToolNodeError (missingText key callId))
              else
                pure
                  ( ToolOutputCommand
                      command
                        { commandUpdate =
                            Just (Object (KeyMap.insert (Key.fromText key) (Array (V.fromList (map (messageToValue . named callId) messages))) update))
                        }
                  )
      _ -> throwIO (ToolNodeError (missingText key callId))
  where
    decode item = maybe (Left "Invalid message found in command update") Right (messageFromValue item)
    named cid message = case message of
      MessageTool tm
        | toolMessageCallId tm == cid
        , isNothing (baseMessageName (toolMessageBase tm)) ->
            MessageTool tm {toolMessageBase = setMessageName (Just name) (toolMessageBase tm)}
      _ -> message
    missingText k cid =
      "Expected exactly one ToolMessage for tool call '" <> cid <> "' in Command.update under '" <> k <> "'."
