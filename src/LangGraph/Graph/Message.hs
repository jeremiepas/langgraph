-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The message roles, statuses and the add-messages reducer.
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
  , MessageUpdate (..)
  -- ^ The shape of one update a caller writes to a message list.
  , addMessages
  -- ^ The add-messages reducer over a message list.
  ) where

import Data.List (findIndex)
import qualified Data.Set as Set
import Data.Text (Text)
import LangChain.Core.Messages.Base (MessageError (..))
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

-- | One update a caller writes to a message list.
--
-- A message update carries a message to append, or to replace in place when
-- its identifier is already present; a removal marker names the identifier of
-- the message it removes; the removal-all marker drops everything written
-- before it in the same update and keeps only the messages written after it.
data MessageUpdate
  = -- | A message to append, or to replace in place when its identifier is
    --   already present.
    MessageUpdateMessage Message
  | -- | A removal marker for the identifier of one message.
    MessageUpdateRemove Text
  | -- | The removal-all marker.
    MessageUpdateRemoveAll
  deriving stock (Eq, Show)

-- | The add-messages reducer.
--
-- Starting from the previous list, the reducer appends messages whose
-- identifier is new, replaces in place a message whose identifier already
-- exists, removes a message whose identifier exists when the update carries a
-- removal marker, and removes nothing when the same removal is repeated. A
-- removal marker for an identifier that is absent fails with an error that
-- names the identifier. A removal-all marker drops everything written before
-- it in the same update and keeps only the messages written after it. The
-- reducer accepts an empty list on either side, accepts a single message in
-- place of a list, and returns a new list without changing its inputs.
addMessages :: [Message] -> [MessageUpdate] -> Either MessageError [Message]
addMessages previous updates = go previous Set.empty updates
  where
    go current _removed [] = Right current
    go current removed (update : rest) = case update of
      MessageUpdateRemoveAll ->
        go [] removed rest
      MessageUpdateRemove identifier ->
        case findIndex (\message -> messageId message == Just identifier) current of
          Just _ ->
            let kept = filter (\message -> messageId message /= Just identifier) current
             in go kept (Set.insert identifier removed) rest
          Nothing
            | Set.member identifier removed -> go current removed rest
            | otherwise ->
                Left (MessageError ("Deletion of id " <> identifier <> " not found"))
      MessageUpdateMessage message ->
        case messageId message of
          Nothing -> go (current ++ [message]) removed rest
          Just identifier ->
            case findIndex (\candidate -> messageId candidate == Just identifier) current of
              Just index ->
                let before = take index current
                    after = drop (index + 1) current
                 in go (before ++ (message : after)) removed rest
              Nothing -> go (current ++ [message]) removed rest
