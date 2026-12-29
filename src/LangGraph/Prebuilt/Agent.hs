-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The prebuilt tool-calling agent.
--
-- The agent builder assembles the standard loop from a chat model, a list of
-- tools and options: an @agent@ node and a @tools@ node, routed to the tools,
-- to the end or to a structured-response node. The state schema must hold
-- @messages@ and @remaining_steps@, and @structured_response@ when a response
-- format is given. The @v1@ route schedules the tool node once for all calls,
-- the @v2@ route one task per call; another version is refused. A tool that
-- returns directly ends the run, and the agent stops when the remaining-step
-- limit would be exceeded. Every tool call in the history must have a result
-- before the model is called.
--
-- The @tools@ node runs the tool node on the state; a hook is a node that runs
-- before or after the model. The @v2@ route returns one @tools@ key per tool
-- call, so one task is scheduled per call; the tool messages of that route
-- carry an identifier built from the call, so a call run by two tasks is
-- written once.
--
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
module LangGraph.Prebuilt.Agent
  ( AgentError (..)
  , AgentOptions (..)
  , agentOptions
  , requiredStateKeys
  , checkStateSchema
  , CompiledAgent (..)
  , createReactAgent
  , compileAgent
  , needMoreSteps
  , assemblePrompt
  , chatHistoryError
  , validateChatHistory
  , modelInput
  , supportedVersions
  ) where

import Control.Exception (Exception, throwIO)
import Data.Aeson (Value, object, (.=))
import Data.Maybe (isJust, mapMaybe)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages.AI (newAIMessage)
import LangGraph.Checkpoint.Base (CheckpointSaver)
import LangGraph.Store.Base (Store)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage, setMessageId)
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangChain.Core.Messages.System (SystemMessage (..))
import LangChain.Core.Messages (messageToValue)
import LangGraph.Graph.Message
  ( Message (..)
  , Role (..)
  , ToolCall (..)
  , messageName
  , messageRole
  , messageToolCallId
  , messageToolCalls
  )
import LangGraph.Graph.Schema (FieldInfo (..), GraphSchema, schemaChannels, schemaEncodeState, schemaManaged)
import LangGraph.Graph.State
  ( BranchSpec (..)
  , CompiledGraph
  , NodeBody
  , addConditionalEdges
  , addEdge
  , addNode
  , compileGraph
  , endNode
  , newStateGraph
  , setEntryPoint
  , stateNode
  )
import LangGraph.Prebuilt.Model (ChatModel (..), Prompt (..))
import LangGraph.Prebuilt.Tool (Tool (..))
import LangGraph.Prebuilt.ToolNode
  ( ToolNodeInput (..)
  , ToolNodeOutput (..)
  , ToolNodeUpdate (..)
  , ToolOutput (..)
  , mkToolNode
  , runToolNode
  )
import LangGraph.Runtime (defaultRuntime)

-- | An error of the agent: a refused prompt or a refused chat history.
newtype AgentError = AgentError Text
  deriving (Eq)

-- | Show the message of the error.
instance Show AgentError where
  show (AgentError message) = Text.unpack message

-- | An agent error can abort a run.
instance Exception AgentError

-- | Assemble what the model receives from the prompt and the messages.
--
-- With no prompt the messages pass unchanged. A text prompt becomes a system
-- message before the messages, a message prompt is put before the messages, a
-- function prompt gives its own result, and a prompt of an unsupported shape
-- fails with an 'AgentError' that names the shape.
assemblePrompt :: Maybe Prompt -> [Message] -> IO [Message]
assemblePrompt Nothing messages = pure messages
assemblePrompt (Just prompt) messages =
  case prompt of
    PromptText text ->
      pure (MessageSystem (SystemMessage (emptyBaseMessage (TextContent text))) : messages)
    PromptMessage message -> pure (message : messages)
    PromptFunction f -> f messages
    PromptUnsupported shape ->
      throwIO (AgentError ("Got unexpected type for 'prompt': " <> shape))

-- | The error text of a chat history, when a tool call has no tool result.
--
-- It names the first three unmatched calls. A history in which every tool call
-- has a matching tool message gives nothing.
chatHistoryError :: [Message] -> Maybe Text
chatHistoryError messages
  | null unmatched = Nothing
  | otherwise =
      Just
        ( "Found AIMessages with tool_calls that do not have a corresponding ToolMessage. "
            <> "Here are the first "
            <> Text.pack (show (length firstCalls))
            <> " tool calls without ToolMessages:\n\n"
            <> Text.pack (show firstCalls)
            <> "\n\nEvery tool call (LLM requesting to call a tool) in the message history "
            <> "MUST have a corresponding ToolMessage."
        )
  where
    allCalls = concatMap callsOf messages
    callsOf m@(MessageAI _) = messageToolCalls m
    callsOf _ = []
    answered = Set.fromList (mapMaybe answerOf messages)
    answerOf m@(MessageTool _) = messageToolCallId m
    answerOf _ = Nothing
    unmatched = [c | c <- allCalls, maybe True (`Set.notMember` answered) (toolCallId c)]
    firstCalls = take 3 unmatched

-- | Check the chat history before a model call: every tool call must have a
-- matching tool result, or an 'AgentError' names the first unmatched calls.
validateChatHistory :: [Message] -> IO ()
validateChatHistory messages =
  maybe (pure ()) (throwIO . AgentError) (chatHistoryError messages)

-- | What the model receives for the state messages: the history is checked,
-- then the prompt is assembled.
modelInput :: Maybe Prompt -> [Message] -> IO [Message]
modelInput prompt messages = validateChatHistory messages >> assemblePrompt prompt messages

-- | The options of the agent builder.
data AgentOptions s u c = AgentOptions
  { -- | The chat model.
    agentModel :: ChatModel
  , -- | The tools of the model; an empty list gives the agent with no tool calling.
    agentTools :: [Tool]
  , -- | The state schema; it must declare @messages@ and @remaining_steps@, and
    --   @structured_response@ when a response format is given.
    agentSchema :: GraphSchema s u c
  , -- | Read the message history from the state record.
    agentGetMessages :: s -> [Message]
  , -- | The prompt, if any.
    agentPrompt :: Maybe Prompt
  , -- | The JSON schema of the structured response, if one is wanted.
    agentResponseFormat :: Maybe Value
  , -- | The route version: @v1@ or @v2@.
    agentVersion :: Text
  , -- | A node that runs before each model call (@pre_model_hook@), if any.
    agentPreModelHook :: Maybe (NodeBody s)
  , -- | A node that runs after each model call (@post_model_hook@), if any.
    agentPostModelHook :: Maybe (NodeBody s)
  , -- | Read the remaining-step counter of the state; the default never limits.
    agentRemainingSteps :: s -> Int
  , -- | The checkpointer the graph is run with, if any.
    agentCheckpointer :: Maybe (CheckpointSaver Value)
  , -- | The store the graph is run with, if any.
    agentStore :: Maybe Store
  , -- | The name of the graph, if any.
    agentName :: Maybe Text
  , -- | Whether the run prints debug output.
    agentDebug :: Bool
  , -- | The nodes to interrupt before.
    agentInterruptBefore :: [Text]
  , -- | The nodes to interrupt after.
    agentInterruptAfter :: [Text]
  }

-- | A compiled agent: the graph with the compile options it carries.
data CompiledAgent s u c = CompiledAgent
  { -- | The compiled graph.
    caGraph :: CompiledGraph s u c
  , -- | The checkpointer, if any.
    caCheckpointer :: Maybe (CheckpointSaver Value)
  , -- | The store, if any.
    caStore :: Maybe Store
  , -- | The name of the graph, if any.
    caName :: Maybe Text
  , -- | Whether the run prints debug output.
    caDebug :: Bool
  , -- | The nodes to interrupt before.
    caInterruptBefore :: [Text]
  , -- | The nodes to interrupt after.
    caInterruptAfter :: [Text]
  }

-- | The text the agent answers with when it runs out of steps.
needMoreSteps :: Text
needMoreSteps = "Sorry, need more steps to process this request."

-- | The route versions the builder accepts.
supportedVersions :: [Text]
supportedVersions = ["v1", "v2"]

-- | The options of an agent with no prompt, no response format, no hook and
-- the @v2@ route.
agentOptions :: ChatModel -> [Tool] -> GraphSchema s u c -> (s -> [Message]) -> AgentOptions s u c
agentOptions model tools schema getMessages =
  AgentOptions model tools schema getMessages Nothing Nothing "v2" Nothing Nothing
    (const maxBound) Nothing Nothing Nothing False [] []

-- | The keys the state schema must hold: @messages@, @remaining_steps@ and,
-- when a response format is given, @structured_response@.
requiredStateKeys :: Bool -> [Text]
requiredStateKeys withResponse =
  ["messages", "remaining_steps"] ++ ["structured_response" | withResponse]

-- | Check the state schema for the required keys; the error names every
-- missing key.
checkStateSchema :: Bool -> GraphSchema s u c -> Either AgentError ()
checkStateSchema withResponse schema
  | null missing = Right ()
  | otherwise =
      Left
        ( AgentError
            ( "Missing required key(s) "
                <> Text.pack (show missing)
                <> " in state_schema"
            )
        )
  where
    declared = map infoName (schemaChannels schema ++ schemaManaged schema)
    missing = [k | k <- requiredStateKeys withResponse, k `notElem` declared]

-- | Build the agent graph from a chat model and options.
--
-- The version and the state schema are checked first. The graph starts at the
-- pre-model hook when there is one, else at @agent@. With tools, the node
-- after the model (the post-model hook or @agent@) routes to @tools@ (one key
-- in @v1@, one per call in @v2@), to the structured-response node or to the
-- end, and @tools@ routes back to the entry point, or to the end when a tool
-- that returns directly has answered. With no tool, the model node goes to the
-- structured-response node (a @generate_structured_response@ node that stores
-- the result in @structured_response@) or ends the run. The model receives the
-- checked history with the prompt applied.
createReactAgent :: AgentOptions s u c -> Either AgentError (CompiledGraph s u c)
createReactAgent = fmap caGraph . compileAgent

-- | Build the agent like 'createReactAgent' and compile it with the options
-- (checkpointer, store, name, debug flag and interrupt lists). An interrupt on
-- an unknown node is refused. When the remaining steps are below one the model
-- is not called; below two, a reply with tool calls is replaced by a notice.
compileAgent :: AgentOptions s u c -> Either AgentError (CompiledAgent s u c)
compileAgent opts = do
  if agentVersion opts `elem` supportedVersions
    then Right ()
    else
      Left
        ( AgentError
            ( "Invalid version "
                <> agentVersion opts
                <> ", supported versions are "
                <> Text.intercalate ", " supportedVersions
                <> "."
            )
        )
  checkStateSchema (isJust format) (agentSchema opts)
  let tools = agentTools opts
      model = if null tools then agentModel opts else chatBindTools (agentModel opts) tools
      getMessages = agentGetMessages opts
      notice = MessageAI (newAIMessage (emptyBaseMessage (TextContent needMoreSteps)) [] [] Nothing)
      reply1 m = pure (object ["messages" .= [messageToValue m]])
      agentBody st
        | agentRemainingSteps opts st < 1 = reply1 notice
        | otherwise = do
            input <- modelInput (agentPrompt opts) (getMessages st)
            reply <- chatInvoke model input defaultRuntime
            if agentRemainingSteps opts st < 2 && not (null (messageToolCalls reply))
              then reply1 notice
              else reply1 reply
      structuredBody schemaValue st = do
        value <- chatStructured model schemaValue (getMessages st) defaultRuntime
        pure (object ["structured_response" .= value])
      structuredName = "generate_structured_response"
      afterAgent = maybe endNode (const structuredName) format
      entry = maybe "agent" (const "pre_model_hook") (agentPreModelHook opts)
      modelSide = maybe "agent" (const "post_model_hook") (agentPostModelHook opts)
      toolsNode = mkToolNode tools
      perCall = agentVersion opts == "v2"
      toolsBody st = do
        out <- runToolNode toolsNode defaultRuntime (InputState (schemaEncodeState (agentSchema opts) st))
        pure (object ["messages" .= map (messageToValue . stamp perCall) (outputMessages out)])
      direct = [toolName t | t <- tools, toolReturnDirect t]
      routeModel st = pure $ case reverse (getMessages st) of
        m : _
          | messageRole m == Assistant
          , calls@(_ : _) <- messageToolCalls m ->
              if perCall then map (const "tools") calls else ["tools"]
        _ -> [afterAgent]
      routeTools st =
        let answered = takeWhile ((/= Assistant) . messageRole) (reverse (getMessages st))
         in pure [if any (maybe False (`elem` direct) . messageName) answered then endNode else entry]
      branch f = BranchSpec "route" f Nothing
      built = do
        g0 <- addNode "agent" (stateNode agentBody) (newStateGraph (agentSchema opts))
        g1 <- case agentPreModelHook opts of
          Nothing -> Right g0
          Just hook -> addNode "pre_model_hook" (stateNode hook) g0 >>= addEdge "pre_model_hook" "agent"
        g2 <- case agentPostModelHook opts of
          Nothing -> Right g1
          Just hook -> addNode "post_model_hook" (stateNode hook) g1 >>= addEdge "agent" "post_model_hook"
        g3 <- setEntryPoint entry g2
        g4 <- case format of
          Nothing -> Right g3
          Just fmt -> do
            g <- addNode structuredName (stateNode (structuredBody fmt)) g3
            addEdge structuredName endNode g
        if null tools
          then addEdge modelSide afterAgent g4
          else do
            g5 <- addNode "tools" (stateNode toolsBody) g4
            g6 <- addConditionalEdges modelSide (branch routeModel) g5
            if null direct
              then addEdge "tools" entry g6
              else addConditionalEdges "tools" (branch routeTools) g6
  g <- either (Left . AgentError . Text.pack . show) Right built
  cg <-
    either
      (Left . AgentError . Text.pack . show)
      Right
      (compileGraph (agentInterruptBefore opts ++ agentInterruptAfter opts) g)
  pure
    CompiledAgent
      { caGraph = cg
      , caCheckpointer = agentCheckpointer opts
      , caStore = agentStore opts
      , caName = agentName opts
      , caDebug = agentDebug opts
      , caInterruptBefore = agentInterruptBefore opts
      , caInterruptAfter = agentInterruptAfter opts
      }
  where
    format = agentResponseFormat opts

-- | The tool messages of a tool node output.
outputMessages :: ToolNodeOutput -> [Message]
outputMessages out = case out of
  OutputList os -> [m | ToolOutputMessage m <- os]
  OutputMapping _ ms -> ms
  OutputUpdates us -> [m | UpdateMessage _ m <- us]

-- | Give a tool message an identifier built from its call, when asked, so the
-- same call run by two tasks writes one message.
stamp :: Bool -> Message -> Message
stamp True (MessageTool tm) =
  MessageTool tm {toolMessageBase = setMessageId (Just ("tool-" <> toolMessageCallId tm)) (toolMessageBase tm)}
stamp _ m = m
