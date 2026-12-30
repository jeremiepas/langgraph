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
-- The module also provides the two agent states, each with its graph schema:
-- 'AgentState' holds the messages and the remaining-step counter, and
-- 'AgentStateWithResponse' adds the structured response. Their schemas read an
-- update from an object with a @messages@ key of message-like values and a
-- @structured_response@ key, and a run fills the remaining-step counter.
module LangGraph.Prebuilt.Model
  ( ChatModel (..)
  , AgentState (..)
  , AgentStateWithResponse (..)
  , AgentUpdate (..)
  , Prompt (..)
  , mkChatModel
  , scriptedModel
  , agentStateSchema
  , agentResponseSchema
  ) where

import Data.Aeson (Value (..), (.=))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Text (Text)
import LangChain.Core.Messages (messageToValue)
import LangGraph.Channels.LastValue (LastValue, newLastValue)
import LangGraph.Channels.Declare (mkField, mkStateSpec)
import Data.Proxy (Proxy (..))
import LangGraph.Checkpoint.Serde.Base (defaultSerdeConfig, loadsTyped, serdeTags, withAllowedTags)
import LangGraph.Checkpoint.Serde.Types ()
import LangGraph.Graph.Message
  ( Message
  , messagesField
  , messagesFromValue
  , prepareMessagesValue
  )
import LangGraph.Graph.Schema
  ( ChannelKind (..)
  , FieldInfo (..)
  , GraphSchema
  , mkGraphSchema
  , withRemainingSteps
  , withStateCodec
  , withUpdateHook
  )
import LangGraph.Prebuilt.Tool (Tool)
import LangGraph.Types (Runtime)
import qualified LangGraph.Types as Types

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

-- | A partial update of an agent state: the writes to the message history and
-- to the structured response, each absent when the update leaves it alone.
data AgentUpdate = AgentUpdate
  { -- | The writes to the message history.
    agentUpdateMessages :: Maybe [Types.ChannelUpdate [Message]]
  , -- | The writes to the structured response.
    agentUpdateResponse :: Maybe [Types.ChannelUpdate Value]
  }

-- | Read an update of an agent state from JSON: the @messages@ key holds
-- message-like values and the @structured_response@ key any JSON value; any
-- other key is ignored.
decodeAgentUpdate :: Value -> Either Text AgentUpdate
decodeAgentUpdate (Object o) = do
  messages <- traverse (fmap (\ms -> [Types.ChannelUpdateValue ms]) . messagesFromValue) (KeyMap.lookup "messages" o)
  pure
    AgentUpdate
      { agentUpdateMessages = messages
      , agentUpdateResponse = (\v -> [Types.ChannelUpdateValue v]) <$> KeyMap.lookup "structured_response" o
      }
decodeAgentUpdate _ = Left "expected an object update"

-- | The fields of an agent state as JSON.
stateObject :: [Message] -> Int -> [(Aeson.Key, Value)]
stateObject messages remaining =
  ["messages" .= map messageToValue messages, "remaining_steps" .= remaining]

-- | The graph schema of 'AgentState': a @messages@ field using add-messages
-- and the managed @remaining_steps@ counter, which a run fills in.
agentStateSchema :: GraphSchema AgentState AgentUpdate ()
agentStateSchema =
  withRemainingSteps (\n s -> s {agentRemainingSteps = n}) $
    withUpdateHook (\s -> prepareMessagesValue (agentMessages s)) $
      withStateCodec
        (\s -> Aeson.object (stateObject (agentMessages s) (agentRemainingSteps s)))
        decodeAgentUpdate $
          mkGraphSchema
            ( mkStateSpec
                (AgentState [] maxBound)
                [messagesField (\s ms -> s {agentMessages = ms}) agentUpdateMessages]
            )
            [FieldInfo "messages" BinaryOperatorKind Nothing]

-- | The graph schema of 'AgentStateWithResponse': 'agentStateSchema' with a
-- @structured_response@ field that holds the last response written.
agentResponseSchema :: GraphSchema AgentStateWithResponse AgentUpdate ()
agentResponseSchema =
  withRemainingSteps (\n s -> s {agentRespRemainingSteps = n}) $
    withUpdateHook (\s -> prepareMessagesValue (agentRespMessages s)) $
      withStateCodec
        ( \s ->
            Aeson.object
              ( stateObject (agentRespMessages s) (agentRespRemainingSteps s)
                  ++ ["structured_response" .= agentStructuredResponse s]
              )
        )
        decodeAgentUpdate $
          mkGraphSchema
            ( mkStateSpec
                (AgentStateWithResponse [] maxBound Nothing)
                [ messagesField (\s ms -> s {agentRespMessages = ms}) agentUpdateMessages
                , mkField
                    "structured_response"
                    (newLastValue "structured_response" :: LastValue Value)
                    (\s v -> s {agentStructuredResponse = if v == Null then Nothing else Just v})
                    Null
                    agentUpdateResponse
                    -- a JSON value is not on the default allowlist
                    (loadsTyped (withAllowedTags (serdeTags (Proxy :: Proxy Value)) defaultSerdeConfig))
                ]
            )
            [ FieldInfo "messages" BinaryOperatorKind Nothing
            , FieldInfo "structured_response" LastValueKind Nothing
            ]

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
