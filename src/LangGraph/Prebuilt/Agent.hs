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
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
module LangGraph.Prebuilt.Agent
  ( AgentError (..)
  , AgentOptions (..)
  , agentOptions
  , requiredStateKeys
  , checkStateSchema
  , createReactAgent
  , assemblePrompt
  , chatHistoryError
  , validateChatHistory
  , modelInput
  ) where

import Control.Exception (Exception, throwIO)
import Data.Aeson (Value, object, (.=))
import Data.Maybe (isJust, mapMaybe)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.System (SystemMessage (..))
import LangChain.Core.Messages (messageToValue)
import LangGraph.Graph.Message (Message (..), ToolCall (..), messageToolCallId, messageToolCalls)
import LangGraph.Graph.Schema (FieldInfo (..), GraphSchema, schemaChannels, schemaManaged)
import LangGraph.Graph.State
  ( CompiledGraph
  , addEdge
  , addNode
  , compileGraph
  , endNode
  , newStateGraph
  , setEntryPoint
  , stateNode
  )
import LangGraph.Prebuilt.Model (ChatModel (..), Prompt (..))
import LangGraph.Prebuilt.Tool (Tool)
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
  }

-- | The options of an agent with no prompt and no response format.
agentOptions :: ChatModel -> [Tool] -> GraphSchema s u c -> (s -> [Message]) -> AgentOptions s u c
agentOptions model tools schema getMessages =
  AgentOptions model tools schema getMessages Nothing Nothing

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
-- The state schema is checked first. With no tool, the graph holds a single
-- @agent@ node that starts the run and ends it; with a response format it is
-- followed by a @generate_structured_response@ node that stores the result in
-- @structured_response@. The model receives the checked history with the
-- prompt applied. Tool calling is not assembled yet, so a non-empty tool list
-- is refused.
createReactAgent :: AgentOptions s u c -> Either AgentError (CompiledGraph s u c)
createReactAgent opts = do
  checkStateSchema (isJust format) (agentSchema opts)
  if null (agentTools opts) then Right () else Left (AgentError "Tool calling is not supported yet.")
  let model = agentModel opts
      agentBody st = do
        input <- modelInput (agentPrompt opts) (agentGetMessages opts st)
        reply <- chatInvoke model input defaultRuntime
        pure (object ["messages" .= [messageToValue reply]])
      structuredBody schemaValue st = do
        value <- chatStructured model schemaValue (agentGetMessages opts st) defaultRuntime
        pure (object ["structured_response" .= value])
      structuredName = "generate_structured_response"
      built = do
        g0 <- addNode "agent" (stateNode agentBody) (newStateGraph (agentSchema opts))
        g1 <- setEntryPoint "agent" g0
        case format of
          Nothing -> addEdge "agent" endNode g1
          Just fmt -> do
            g2 <- addNode structuredName (stateNode (structuredBody fmt)) g1
            g3 <- addEdge "agent" structuredName g2
            addEdge structuredName endNode g3
  g <- either (Left . AgentError . Text.pack . show) Right built
  either (Left . AgentError . Text.pack . show) Right (compileGraph [] g)
  where
    format = agentResponseFormat opts
