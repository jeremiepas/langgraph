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
  , assemblePrompt
  , chatHistoryError
  , validateChatHistory
  , modelInput
  ) where

import Control.Exception (Exception, throwIO)
import Data.Maybe (mapMaybe)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.System (SystemMessage (..))
import LangGraph.Graph.Message (Message (..), ToolCall (..), messageToolCallId, messageToolCalls)
import LangGraph.Prebuilt.Model (Prompt (..))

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
