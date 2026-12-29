-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
{-# OPTIONS_GHC -Wno-orphans #-}
-- | The message roles, statuses, the add-messages reducer and the messages state.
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
  , MessagesState (..)
  -- ^ The messages state: one field holding the message list.
  , MessagesUpdate (..)
  -- ^ A partial update of the messages state.
  , messagesState
  -- ^ The graph schema of the messages state.
  ) where

import qualified Data.Aeson as Aeson
import qualified Data.ByteString.Lazy as ByteStringLazy
import Data.List (findIndex)
import qualified Data.Set as Set
import Data.Text (Text)
import LangChain.Core.Messages (messageFromValue, messageToValue)
import LangChain.Core.Messages.Base (MessageError (..))
import LangChain.Core.Messages.Modifier (RemoveMessage (..))
import LangGraph.Channels.BinaryOperatorAggregate
  ( BinaryOperatorAggregate
  , newBinaryOperatorAggregate
  )
import LangGraph.Channels.Declare (mkField, mkStateSpec)
import LangGraph.Checkpoint.Serde.Base
  ( SerdeType (..)
  , TypeTag (..)
  , defaultSerdeConfig
  , loadsTyped
  )
import LangGraph.Checkpoint.Serde.JsonPlus ()
import LangGraph.Graph.Schema
  ( ChannelKind (..)
  , FieldInfo (..)
  , GraphSchema
  , mkGraphSchema
  )
import qualified LangGraph.Types as Types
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

-- | A message serializes as its JSON encoding under the @LangChain.Message@ tag.
instance SerdeType Message where
  serdeTag _ = TypeTag "LangChain.Message"
  serdeEncode = ByteStringLazy.toStrict . Aeson.encode . messageToValue
  serdeDecode bytes = case Aeson.decodeStrict bytes >>= messageFromValue of
    Just message -> Right message
    Nothing -> Left "invalid message payload"

-- | The messages state: its only field is the message history.
newtype MessagesState = MessagesState
  { -- | The message history, merged with the add-messages reducer.
    messagesStateMessages :: [Message]
  }
  deriving stock (Eq, Show)

-- | A partial update of the messages state.
newtype MessagesUpdate = MessagesUpdate
  { -- | The writes to the message field, absent when the update leaves it alone.
    messagesUpdateMessages :: Maybe [Types.ChannelUpdate [Message]]
  }

-- | Read the messages of a write as add-messages updates. A remove message
--   whose identifier is @__remove_all__@ is the removal-all marker; any other
--   remove message is a removal marker.
messagesToUpdates :: [Message] -> [MessageUpdate]
messagesToUpdates = map toUpdate
  where
    toUpdate (MessageRemove (RemoveMessage identifier))
      | identifier == "__remove_all__" = MessageUpdateRemoveAll
      | otherwise = MessageUpdateRemove identifier
    toUpdate message = MessageUpdateMessage message

-- | The binary operator of the message channel: add-messages. A write the
--   reducer refuses, such as the removal of an absent identifier, leaves the
--   previous list unchanged because a binary operator cannot fail.
mergeMessages :: [Message] -> [Message] -> [Message]
mergeMessages previous new =
  either (const previous) id (addMessages previous (messagesToUpdates new))

-- | The graph schema of the messages state: one @messages@ field held by a
--   binary-operator aggregate channel using 'addMessages', starting empty.
messagesState :: GraphSchema MessagesState MessagesUpdate ()
messagesState =
  mkGraphSchema
    ( mkStateSpec
        (MessagesState [])
        [ mkField
            "messages"
            (newBinaryOperatorAggregate mergeMessages (Just []) :: BinaryOperatorAggregate [Message])
            (\_ messages -> MessagesState messages)
            []
            messagesUpdateMessages
            (loadsTyped defaultSerdeConfig)
        ]
    )
    [FieldInfo "messages" BinaryOperatorKind Nothing]
