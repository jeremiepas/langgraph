-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
{-# OPTIONS_GHC -Wno-orphans #-}
-- | The message roles, statuses, the add-messages reducer and the messages state.
--
-- A message-like value, such as a @(role, text)@ pair or an object with
-- @role@, @content@ and an optional @id@, is converted to a message wherever a
-- message is accepted, and a message without an identifier receives a unique
-- one when it enters the state ('addMessagesIO' and the update hook of
-- 'messagesState').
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
  , MessageLike (..)
  -- ^ A value accepted in place of a message: a pair, an object or a message.
  , addMessages
  -- ^ The add-messages reducer over a message list.
  , addMessage
  -- ^ The add-messages reducer with a single message in place of a list.
  , addMessagesIO
  -- ^ The add-messages reducer over message-like values, filling in identifiers.
  , ensureMessageId
  -- ^ Give a message a unique identifier when it has none.
  , messagesField
  -- ^ The @messages@ field of a state, for a state with more fields. Its
  --   channel alone does not assign identifiers or refuse the removal of an
  --   unknown identifier: a schema using it MUST also add
  --   @withUpdateHook (prepareMessagesValue ...)@.
  , messagesFromValue
  -- ^ Read the message-like values of a JSON @messages@ entry as messages.
  , prepareMessagesValue
  -- ^ Complete the @messages@ key of a JSON update against the state's messages.
  , MessagesState (..)
  -- ^ The messages state: one field holding the message list.
  , MessagesUpdate (..)
  -- ^ A partial update of the messages state.
  , messagesState
  -- ^ The graph schema of the messages state.
  ) where

import qualified Data.Aeson as Aeson
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.ByteString.Lazy as ByteStringLazy
import Data.List (findIndex)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages (messageFromValue, messageToValue)
import LangChain.Core.Messages.Base (MessageError (..), ensureId, setMessageId)
import LangChain.Core.Messages.Utils (MessageLike (..), toMessages)
import qualified LangChain.Core.Messages.AI as AIModule
import qualified LangChain.Core.Messages.Chat as ChatModule
import qualified LangChain.Core.Messages.Function as FunctionModule
import qualified LangChain.Core.Messages.Human as HumanModule
import qualified LangChain.Core.Messages.System as SystemModule
import qualified LangChain.Core.Messages.Tool as ToolModule
import LangChain.Core.Messages.Modifier (RemoveMessage (..))
import LangGraph.Channels.BinaryOperatorAggregate
  ( BinaryOperatorAggregate
  , newBinaryOperatorAggregate
  )
import LangGraph.Channels.Declare (SomeField, mkField, mkStateSpec)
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
  , withStateCodec
  , withUpdateHook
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
                Left
                  ( MessageError
                      ( "Attempting to delete a message with an ID that doesn't exist ('"
                          <> identifier
                          <> "')"
                      )
                  )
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

-- | The add-messages reducer with a single message in place of a list.
addMessage :: [Message] -> Message -> Either MessageError [Message]
addMessage previous message = addMessages previous (messagesToUpdates [message])

-- | Replace the identifier of a message. A removal marker keeps the identifier
--   it names.
withMessageId :: Text -> Message -> Message
withMessageId i message = case message of
  MessageHuman m -> MessageHuman m {HumanModule.humanMessageBase = set (HumanModule.humanMessageBase m)}
  MessageSystem m -> MessageSystem m {SystemModule.systemMessageBase = set (SystemModule.systemMessageBase m)}
  MessageAI m -> MessageAI m {AIModule.aiMessageBase = set (AIModule.aiMessageBase m)}
  MessageTool m -> MessageTool m {ToolModule.toolMessageBase = set (ToolModule.toolMessageBase m)}
  MessageChat m -> MessageChat m {ChatModule.chatMessageBase = set (ChatModule.chatMessageBase m)}
  MessageFunction m -> MessageFunction m {FunctionModule.functionMessageBase = set (FunctionModule.functionMessageBase m)}
  MessageRemove _ -> message
  where
    set = setMessageId (Just i)

-- | Give a message a unique identifier when it has none or an empty one; a
--   message that already has an identifier keeps it, and so does a removal
--   marker.
ensureMessageId :: Message -> IO Message
ensureMessageId message@(MessageRemove _) = pure message
ensureMessageId message = case messageId message of
  Just i | not (Text.null i) -> pure message
  _ -> (`withMessageId` message) <$> ensureId Nothing

-- | The add-messages reducer over message-like values. Every value is
--   converted to a message, a message without an identifier receives a unique
--   one, and the reducer is applied to the previous list; the previous list
--   gets identifiers too.
addMessagesIO :: [Message] -> [MessageLike] -> IO (Either MessageError [Message])
addMessagesIO previous likes = case toMessages likes of
  Left failure -> pure (Left failure)
  Right messages -> do
    previous' <- mapM ensureMessageId previous
    messages' <- mapM ensureMessageId messages
    pure (addMessages previous' (messagesToUpdates messages'))

-- | Read the @messages@ value of an update as messages. A list holds
--   message-like values (a pair is a two-element list inside it); a single
--   object or text stands for one message.
messagesFromValue :: Aeson.Value -> Either Text [Message]
messagesFromValue value = case value of
  Aeson.Array items -> convert (foldr (:) [] items)
  single -> convert [single]
  where
    convert vs = do
      likes <- traverse readLike vs
      either (\(MessageError reason) -> Left reason) Right (toMessages likes)
    readLike v = case Aeson.fromJSON v of
      Aeson.Success like -> Right like
      Aeson.Error reason -> Left (Text.pack reason)

-- | Read a partial update of the messages state from JSON: an object whose
--   @messages@ key holds message-like values; a missing key leaves the field
--   alone.
decodeMessagesUpdate :: Aeson.Value -> Either Text MessagesUpdate
decodeMessagesUpdate (Aeson.Object o) = case KeyMap.lookup "messages" o of
  Nothing -> Right (MessagesUpdate Nothing)
  Just v -> (\ms -> MessagesUpdate (Just [Types.ChannelUpdateValue ms])) <$> messagesFromValue v
decodeMessagesUpdate _ = Left "expected an object with a messages key"

-- | Complete an update of the messages state before it is written: every
--   message gets an identifier, and a removal of an identifier that is neither
--   in the state nor written earlier in the update is refused naming it.
prepareMessagesUpdate :: MessagesState -> Aeson.Value -> IO (Either Text Aeson.Value)
prepareMessagesUpdate (MessagesState previous) = prepareMessagesValue previous

-- | Complete the @messages@ key of a JSON update against the messages already
--   in the state: the message-like values are converted, every message gets an
--   identifier, and a removal of an identifier that is neither in the state nor
--   written earlier in the update is refused naming it. The other keys of the
--   update, and an update with no @messages@ key, are left as they are.
prepareMessagesValue :: [Message] -> Aeson.Value -> IO (Either Text Aeson.Value)
prepareMessagesValue previous v = case v of
  Aeson.Object o | Just raw <- KeyMap.lookup "messages" o -> case messagesFromValue raw of
    Left reason -> pure (Left reason)
    Right messages0 -> do
      messages <- mapM ensureMessageId messages0
      pure $ case addMessages previous (messagesToUpdates messages) of
        Left (MessageError reason) -> Left reason
        Right _ -> Right (Aeson.Object (KeyMap.insert "messages" (Aeson.toJSON (map messageToValue messages)) o))
  _ -> pure (Right v)

-- | The graph schema of the messages state: one @messages@ field held by a
--   binary-operator aggregate channel using 'addMessages', starting empty.
--   It is usable as it is: its codec reads an update from an object with a
--   @messages@ key of message-like values, writes the state the same way, and
--   its update hook fills in identifiers and refuses the removal of an unknown
--   identifier.
messagesState :: GraphSchema MessagesState MessagesUpdate ()
messagesState =
  withUpdateHook prepareMessagesUpdate $
    withStateCodec
      (\(MessagesState ms) -> Aeson.object ["messages" Aeson..= map messageToValue ms])
      decodeMessagesUpdate $
  mkGraphSchema
    ( mkStateSpec
        (MessagesState [])
        [messagesField (\_ messages -> MessagesState messages) messagesUpdateMessages]
    )
    [FieldInfo "messages" BinaryOperatorKind Nothing]

-- | The @messages@ field of a state: a binary-operator aggregate channel using
--   'addMessages', starting empty. It takes the setter of the state record and
--   the extraction of the field's writes from the update record, so a state
--   with more fields than 'MessagesState' declares the same field.
messagesField ::
  (s -> [Message] -> s) ->
  (u -> Maybe [Types.ChannelUpdate [Message]]) ->
  SomeField s u
messagesField set updates =
  mkField
    "messages"
    (newBinaryOperatorAggregate mergeMessages (Just []) :: BinaryOperatorAggregate [Message])
    set
    []
    updates
    (loadsTyped defaultSerdeConfig)
