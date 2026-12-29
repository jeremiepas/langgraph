-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The chat model port of the prebuilt agent.
--
-- A chat model is a record of functions, so no provider is a dependency: it
-- is invoked with messages and a runtime, may bind a list of tools, and can
-- produce a structured response from a response schema. A caller supplies a
-- scripted model for tests.
--
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
module LangGraph.Prebuilt.Model
  ( ChatModel (..)
  , AgentState (..)
  , AgentStateWithResponse (..)
  , Prompt (..)
  , mkChatModel
  , scriptedModel
  ) where

import Data.Aeson (Value (..))
import Data.Text (Text)
import LangGraph.Graph.Message (Message)
import LangGraph.Prebuilt.Tool (Tool)
import LangGraph.Types (Runtime)

-- | A chat model as a record of functions; no provider is involved.
data ChatModel = ChatModel
  { -- | Invoke the model with the messages and the runtime of the run.
    chatInvoke :: [Message] -> Runtime -> IO Message
  , -- | Bind a list of tools, so later invocations may return tool calls. A
    --   model used without binding still invokes.
    chatBindTools :: [Tool] -> ChatModel
  , -- | Produce a structured response (a JSON value) from a JSON response
    --   schema, the messages and the runtime.
    chatStructured :: Value -> [Message] -> Runtime -> IO Value
  }

-- | Build a chat model from an invoke function and a structured-response
-- function. Binding tools leaves the model unchanged.
mkChatModel
  :: ([Message] -> Runtime -> IO Message)
  -> (Value -> [Message] -> Runtime -> IO Value)
  -> ChatModel
mkChatModel invoke structured = model
  where
    model = ChatModel
      { chatInvoke = invoke
      , chatBindTools = const model
      , chatStructured = structured
      }

-- | A scripted model for tests: it answers with a pure function of the
-- messages and ignores bound tools. Its structured response is the JSON
-- @null@.
scriptedModel :: ([Message] -> Message) -> ChatModel
scriptedModel f = mkChatModel (\ms _ -> pure (f ms)) (\_ _ _ -> pure Null)

-- | The state of the agent: the messages and the remaining-step counter.
data AgentState = AgentState
  { -- | The message history.
    agentMessages :: [Message]
  , -- | The number of steps the run may still take.
    agentRemainingSteps :: Int
  }
  deriving (Eq, Show)

-- | The agent state extended with the structured response.
data AgentStateWithResponse = AgentStateWithResponse
  { -- | The message history.
    agentRespMessages :: [Message]
  , -- | The number of steps the run may still take.
    agentRespRemainingSteps :: Int
  , -- | The structured response, once the model produced it.
    agentStructuredResponse :: Maybe Value
  }
  deriving (Eq, Show)

-- | The prompt forms of the agent builder.
data Prompt
  = -- | A text prompt, sent as a system message before the messages.
    PromptText Text
  | -- | A message prompt, sent before the messages.
    PromptMessage Message
  | -- | A function from the messages to the messages the model receives.
    PromptFunction ([Message] -> IO [Message])
  | -- | A prompt of an unsupported shape, named; the agent refuses it.
    PromptUnsupported Text
