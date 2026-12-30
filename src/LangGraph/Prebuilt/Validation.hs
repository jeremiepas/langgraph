-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The validation node.
--
-- The node checks the tool calls of the last assistant message against the
-- validator registered under each tool name, without running the tools. A
-- valid call gives a tool message with the validated arguments, an invalid
-- call an error tool message with the validator's text. Results follow call
-- order; an unknown tool name or a last message that is not an assistant
-- message is refused; each refusal is prefixed with the node name.
module LangGraph.Prebuilt.Validation
  ( Validator (..)
  , ValidationOptions (..)
  , defaultValidationOptions
  , defaultFormatError
  , ValidationError (..)
  , validationNode
  ) where

import Control.Concurrent.Async (mapConcurrently)
import Control.Exception (Exception, throwIO)
import Data.Aeson (Value (..))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (toList)
import Data.List (find)
import Data.Text (Text)
import Data.Text qualified as Text
import Data.Text.Encoding qualified as TextEncoding
import LangChain.Core.Messages (messageFromValue)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage, setMessageName)
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , Role (..)
  , ToolCall (..)
  , messageRole
  , messageToolCalls
  )
import LangGraph.Prebuilt.ToolNode (InputShape (..), ToolNodeInput (..), ToolNodeOutput (..), ToolOutput (..))

-- | A validator for the arguments of one tool: it checks the JSON arguments
-- against its schema and answers the validated arguments or an error text.
newtype Validator = Validator
  { -- | Run the validator on the arguments of one call.
    runValidator :: Value -> IO (Either Text Value)
  }

-- | The options of a validation node.
data ValidationOptions = ValidationOptions
  { -- | Turn the validator's error text and the call into the content of the
    --   error tool message.
    validationFormatError :: Text -> ToolCall -> Text
  , -- | The name of the node.
    validationNodeName :: Text
  , -- | The key of the messages in a mapping input and output.
    validationMessagesKey :: Text
  }

-- | The default options: the default error formatter, the node name
-- @validation@ and the messages key @messages@.
defaultValidationOptions :: ValidationOptions
defaultValidationOptions =
  ValidationOptions
    { validationFormatError = defaultFormatError
    , validationNodeName = "validation"
    , validationMessagesKey = "messages"
    }

-- | The default error formatter: the error text followed by a request to fix
-- every validation error.
defaultFormatError :: Text -> ToolCall -> Text
defaultFormatError err _ = err <> "\n\nRespond after fixing all validation errors."

-- | An error of the validation node: the text names the problem.
newtype ValidationError = ValidationError Text
  deriving (Eq)

instance Show ValidationError where
  show (ValidationError message) = Text.unpack message

instance Exception ValidationError

-- | Validate the tool calls of the last assistant message, in parallel, and
-- return one tool message per call in call order. The tools are never run. The
-- output shape follows the input shape. An unknown tool name, or a last
-- message that is not an assistant message, throws a 'ValidationError'.
validationNode
  :: ValidationOptions
  -> [(Text, Validator)]
  -> ToolNodeInput
  -> IO ToolNodeOutput
validationNode options validators input = do
  (shape, calls) <- either refuse pure (readInput (validationMessagesKey options) input)
  results <- mapConcurrently validateCall calls
  pure $ case shape of
    ShapeList -> OutputList (map ToolOutputMessage results)
    ShapeMapping -> OutputMapping (validationMessagesKey options) results
  where
    -- Every refusal reports the name of the node that raised it.
    refuse :: Text -> IO a
    refuse message = throwIO (ValidationError ("[" <> validationNodeName options <> "] " <> message))
    validateCall call = do
      validator <- case find ((== toolCallName call) . fst) validators of
        Just (_, v) -> pure v
        Nothing ->
          refuse
            ( "No validator found for tool '" <> toolCallName call <> "'. Available validators: ["
                <> Text.intercalate ", " (map fst validators) <> "]."
            )
      outcome <- runValidator validator (toolCallArgs call)
      pure $ case outcome of
        Right validated -> toolMessage MessageSuccess call (encodeText validated)
        Left err -> toolMessage MessageStatusError call (validationFormatError options err call)

-- | Read the output shape and the calls of the last assistant message.
readInput :: Text -> ToolNodeInput -> Either Text (InputShape, [ToolCall])
readInput key input = case input of
  InputToolCalls calls -> Right (ShapeMapping, calls)
  InputToolCallsWithState calls _ -> Right (ShapeMapping, calls)
  InputMessages messages -> (,) ShapeList <$> lastCalls messages
  InputMapping value -> fromObject value
  InputState value -> fromObject value
  where
    fromObject value = case value of
      Object object
        | Just (Array items) <- KeyMap.lookup (Key.fromText key) object -> do
            messages <- traverse decode (toList items)
            (,) ShapeMapping <$> lastCalls messages
      _ -> Left "No message found in input"
    decode item = maybe (Left "Invalid message found in input") Right (messageFromValue item)
    lastCalls [] = Left "No message found in input"
    lastCalls messages =
      let ai = last messages
       in if messageRole ai == Assistant
            then Right (messageToolCalls ai)
            else Left "No tool calls found in the last message: it is not an assistant message"

-- | A tool message answering a call with the given status and content.
toolMessage :: MessageStatus -> ToolCall -> Text -> Message
toolMessage status call text =
  MessageTool
    ToolMessage
      { toolMessageBase = setMessageName (Just (toolCallName call)) (emptyBaseMessage (TextContent text))
      , toolMessageCallId = maybe "" id (toolCallId call)
      , toolMessageArtifact = Nothing
      , toolMessageStatus = status
      }

-- | Encode a JSON value as compact text.
encodeText :: Value -> Text
encodeText = TextEncoding.decodeUtf8 . LBS.toStrict . Aeson.encode
