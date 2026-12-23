-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The message roles, statuses and values.
--
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
--
-- This module re-exports the public names of 'LangChain.Core.Messages.Types'.
-- New code may import the message, role and tool-call types and their accessors
-- through this module.
module LangGraph.Graph.Message
  ( Message (..)
  -- ^ A message of any concrete type, summed over the seven message constructors.
  , MessageChunk (..)
  -- ^ A streamed fragment of any concrete message type.
  , Role (..)
  -- ^ The speaker of a message.
  , ToolCall (..)
  -- ^ A call to a tool, with its identifier, name and arguments.
  , MessageStatus (..)
  -- ^ The status of a message, success or error.
  , messageType
  -- ^ Read the Python type name of a message.
  , messageId
  -- ^ Read the optional identifier of a message.
  , messageName
  -- ^ Read the optional name of a message.
  , messageContent
  -- ^ Read the content of a message.
  , messageAdditionalKwargs
  -- ^ Read the additional data of a message.
  , messageResponseMetadata
  -- ^ Read the response metadata of a message.
  , messageText
  -- ^ Read the content of a message as one text.
  , messageRole
  -- ^ Read the speaker of a message.
  , messageToolCalls
  -- ^ Read the valid tool calls of a message.
  , messageInvalidToolCalls
  -- ^ Read the invalid tool calls of a message.
  , messageToolCallId
  -- ^ Read the identifier of the call a tool message answers.
  , messageStatus
  -- ^ Read the status of a message.
  , messageBase
  -- ^ Read the common fields of a message.
  , messageChunkToMessage
  -- ^ Convert a message chunk to its parent message.
  , messageToChunk
  -- ^ Convert a message to a chunk of its own type.
  , addMessageChunk
  -- ^ Add message chunks of one type into the first chunk.
  ) where

import LangChain.Core.Messages.Types
  ( Message (..)
  , MessageChunk (..)
  , Role (..)
  , ToolCall (..)
  , MessageStatus (..)
  , messageType
  , messageId
  , messageName
  , messageContent
  , messageAdditionalKwargs
  , messageResponseMetadata
  , messageText
  , messageRole
  , messageToolCalls
  , messageInvalidToolCalls
  , messageToolCallId
  , messageStatus
  , messageBase
  , messageChunkToMessage
  , messageToChunk
  , addMessageChunk
  )
