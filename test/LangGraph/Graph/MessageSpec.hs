module LangGraph.Graph.MessageSpec (spec) where

import Data.Aeson (Value (Null), object, (.=))
import Data.List (nub)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as Text
import LangChain.Core.Messages.System qualified as SystemModule
import LangChain.Core.Messages.Base qualified as Base
import LangChain.Core.Messages.Human qualified as HumanModule
import LangChain.Core.Messages.Tool qualified as ToolModule
import LangChain.Core.Messages.Types qualified as Types
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , Role (..)
  , ToolCall (..)
  , messageContent
  , messageId
  , messageName
  , messageResponseMetadata
  , messageRole
  , messageStatus
  , messageText
  , messageToolCallId
  , messageToolCalls
  , messageToChunk
  , MessageLike (..)
  , MessageUpdate (..)
  , MessagesState (..)
  , MessagesUpdate (..)
  , addMessage
  , addMessages
  , addMessagesIO
  , messagesState
  )
import LangChain.Core.Messages.AI qualified as AIModule
import LangGraph.Channels.Declare (assembleState, stepChannels)
import LangGraph.Graph.Schema (schemaDecodeUpdate, schemaEncodeState, schemaInitial, schemaStateSpec)
import LangGraph.Types qualified as GraphTypes
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)

-- | The tests of the re-exported message, role, tool call and status types.
spec :: Spec
spec = describe "LangGraph.Graph.Message" $ do
  describe "messageId" $ do
    it "reads the identifier of a human message and of a tool message" $ do
      messageId humanMessage `shouldBe` Just "m1"
      messageId toolMessage `shouldBe` Just "m4"

  describe "messageName" $ do
    it "reads the name of a human message" $ do
      messageName humanMessage `shouldBe` Just "bob"

  describe "messageText" $ do
    it "reads the text of a human message" $ do
      messageText humanMessage `shouldBe` "Hi"

  describe "messageRole" $ do
    it "reads the role of a human message" $ do
      messageRole humanMessage `shouldBe` Human

  describe "messageContent" $ do
    it "reads the content of a human message" $ do
      messageContent humanMessage
        `shouldBe` Base.TextContent "Hi"

  describe "messageResponseMetadata" $ do
    it "reads the empty response metadata of a human message" $ do
      messageResponseMetadata humanMessage `shouldBe` Map.empty

  describe "messageToolCalls" $ do
    it "reads no tool calls from a human message" $ do
      messageToolCalls humanMessage `shouldBe` []

  describe "messageToolCallId" $ do
    it "reads the call identifier of a tool message and none from a human" $ do
      messageToolCallId toolMessage `shouldBe` Just "call_1"
      messageToolCallId humanMessage `shouldBe` Nothing

  describe "messageStatus" $ do
    it "reads the status of a tool message and none from a human" $ do
      messageStatus toolMessage `shouldBe` Just MessageSuccess
      messageStatus humanMessage `shouldBe` Nothing

  describe "toolCall" $ do
    it "builds a tool call and keeps its name, arguments and type marker" $ do
      let call = ToolModule.toolCall (Just "call_2") "search" (object ["q" .= ("haskell" :: Text)])
      toolCallId call `shouldBe` Just "call_2"
      toolCallName call `shouldBe` "search"
      toolCallArgs call `shouldBe` object ["q" .= ("haskell" :: Text)]
      toolCallType call `shouldBe` Just "tool_call"

  describe "MessageStatus" $ do
    it "exposes success and error" $ do
      map show [MessageSuccess, MessageStatusError]
        `shouldBe` ["MessageSuccess", "MessageStatusError"]

  describe "messageToChunk" $ do
    it "splits a human message into a human chunk" $ do
      messageToChunk humanMessage
        `shouldBe` Just (Types.HumanChunk (HumanModule.HumanMessageChunk humanMessageHuman))

  describe "messagesState" $ do
    it "a fresh messages state is empty" $ do
      schemaInitial messagesState `shouldBe` MessagesState []
      assembleState (schemaStateSpec messagesState) `shouldBe` MessagesState []

    it "a node appends to the message history" $ do
      let hello =
            MessageAI
              ( AIModule.newAIMessage
                  (Base.BaseMessage (Base.TextContent "Hello") Map.empty Map.empty Nothing Nothing)
                  []
                  []
                  Nothing
              )
          update = MessagesUpdate (Just [GraphTypes.ChannelUpdateValue [hello]])
      case stepChannels (schemaStateSpec messagesState) update of
        Left err -> fail (show err)
        Right (next, _) -> do
          let MessagesState final = assembleState next
          map messageText final `shouldBe` ["Hello"]
          map messageRole final `shouldBe` [Assistant]

    it "a second write appends after the first" $ do
      let write m = MessagesUpdate (Just [GraphTypes.ChannelUpdateValue [m]])
          one = humanMessage
          two = toolMessage
      case stepChannels (schemaStateSpec messagesState) (write one) of
        Left err -> fail (show err)
        Right (s1, _) -> case stepChannels s1 (write two) of
          Left err -> fail (show err)
          Right (s2, _) -> assembleState s2 `shouldBe` MessagesState [one, two]

  describe "message-like values" $ do
    it "a message-like pair becomes a message" $ do
      result <- addMessagesIO [] [LikePair "user" (Base.TextContent "Hi")]
      case result of
        Right [m] -> do
          messageRole m `shouldBe` Human
          messageText m `shouldBe` "Hi"
        other -> fail ("unexpected " <> show other)
    it "an object with role, content and id becomes a message that keeps its id" $ do
      result <- addMessagesIO [] [LikeObject (object ["role" .= ("assistant" :: Text), "content" .= ("yo" :: Text), "id" .= ("a-1" :: Text)])]
      case result of
        Right [m] -> do
          messageRole m `shouldBe` Assistant
          messageText m `shouldBe` "yo"
          messageId m `shouldBe` Just "a-1"
        other -> fail ("unexpected " <> show other)
    it "a value that is not a message is refused" $ do
      result <- addMessagesIO [] [LikeObject (object ["role" .= ("wizard" :: Text), "content" .= ("x" :: Text)])]
      either (const True) (const False) result `shouldBe` True
    it "a missing identifier is filled in, distinct for each merge" $ do
      let bare = idless "no id"
      Right first <- addMessagesIO [] [LikeMessage bare]
      Right second <- addMessagesIO [] [LikeMessage bare]
      let ids = map messageId (first ++ second)
      all (maybe False (not . Text.null)) ids `shouldBe` True
      length (nub ids) `shouldBe` 2
    it "an identifier that is already there is kept" $ do
      Right out <- addMessagesIO [] [LikeMessage (withId "keep" "x")]
      map messageId out `shouldBe` [Just "keep"]
  describe "addMessages" $ do
    let previous = [withId "1" "Hello", withAI "2" "Hi there!"]
    it "mixes append, replace and remove" $ do
      let updates =
            [ MessageUpdateMessage (withId "1" "Updated hello")
            , MessageUpdateRemove "2"
            , MessageUpdateMessage (withSystem "3" "New message")
            ]
      fmap (map messageText) (addMessages previous updates) `shouldBe` Right ["Updated hello", "New message"]
      fmap (map messageId) (addMessages previous updates) `shouldBe` Right [Just "1", Just "3"]
    it "refuses the removal of an unknown identifier, naming it" $ do
      case addMessages [withId "1" "a"] [MessageUpdateRemove "2"] of
        Left (Base.MessageError reason) -> reason `shouldSatisfy` Text.isInfixOf "'2'"
        Right _ -> fail "expected an error"
    it "removing the same identifier twice removes nothing more" $ do
      fmap (map messageId) (addMessages previous [MessageUpdateRemove "1", MessageUpdateRemove "1"])
        `shouldBe` Right [Just "2"]
    it "a removal-all marker keeps only what follows it" $ do
      fmap (map messageText) (addMessages previous [MessageUpdateRemoveAll, MessageUpdateMessage (withId "4" "Fresh")])
        `shouldBe` Right ["Fresh"]
    it "accepts an empty list on either side" $ do
      addMessages [] [] `shouldBe` Right []
      fmap (map messageId) (addMessages [] [MessageUpdateMessage (withId "1" "a")]) `shouldBe` Right [Just "1"]
      fmap (map messageId) (addMessages previous []) `shouldBe` Right [Just "1", Just "2"]
    it "accepts a single message in place of a list" $ do
      fmap (map messageText) (addMessage [] (withId "1" "only")) `shouldBe` Right ["only"]
    it "returns a new list and leaves its inputs unchanged" $ do
      let updates = [MessageUpdateMessage (withId "1" "changed")]
      _ <- pure (addMessages previous updates)
      previous `shouldBe` [withId "1" "Hello", withAI "2" "Hi there!"]
      updates `shouldBe` [MessageUpdateMessage (withId "1" "changed")]
  describe "messagesState codec" $ do
    it "is usable as it is: its update is read from message-like values" $ do
      let decoded = schemaDecodeUpdate messagesState (object ["messages" .= [["user", "Hi" :: Text]]])
      case decoded of
        Right (MessagesUpdate (Just [GraphTypes.ChannelUpdateValue [m]])) -> messageText m `shouldBe` "Hi"
        _ -> fail "the update was not read"
      schemaEncodeState messagesState (MessagesState [withId "1" "Hi"]) `shouldSatisfy` \v -> v /= Null
  describe "re-export coverage" $ do
    it "exports the same message, role, tool call and status types as the union" $ do
      sameTypeSets (humanMessage, Human, aiCall, MessageSuccess)
        `shouldBe` (humanMessage, Human, aiCall, MessageSuccess)

    it "reads the same message through the union and the umbrella" $ do
      let throughUnion =
            ( Types.messageId humanMessage
            , Types.messageName humanMessage
            , Types.messageText humanMessage
            , Types.messageRole humanMessage
            , Types.messageToolCallId toolMessage
            , Types.messageStatus toolMessage
            )
          throughUmbrella =
            ( messageId humanMessage
            , messageName humanMessage
            , messageText humanMessage
            , messageRole humanMessage
            , messageToolCallId toolMessage
            , messageStatus toolMessage
            )
      throughUmbrella `shouldBe` throughUnion

-- | Compile-only proof that the umbrella and the union module export the same
-- message, role, tool call and status types. A state-graph module can move from
-- one name set to the other by changing only its import.
sameTypeSets ::
  (Types.Message, Types.Role, Types.ToolCall, Types.MessageStatus) ->
  (Message, Role, ToolCall, MessageStatus)
sameTypeSets = id

-- | A human message with an identifier.
withId :: Text -> Text -> Message
withId i t = MessageHuman (HumanModule.HumanMessage (Base.setMessageId (Just i) (Base.emptyBaseMessage (Base.TextContent t))))

-- | A human message with no identifier.
idless :: Text -> Message
idless t = MessageHuman (HumanModule.HumanMessage (Base.emptyBaseMessage (Base.TextContent t)))

-- | An assistant message with an identifier.
withAI :: Text -> Text -> Message
withAI i t =
  MessageAI (AIModule.newAIMessage (Base.setMessageId (Just i) (Base.emptyBaseMessage (Base.TextContent t))) [] [] Nothing)

-- | A system message with an identifier.
withSystem :: Text -> Text -> Message
withSystem i t =
  MessageSystem (SystemModule.SystemMessage (Base.setMessageId (Just i) (Base.emptyBaseMessage (Base.TextContent t))))

-- | The human message wrapped in the union.
humanMessage :: Message
humanMessage = MessageHuman humanMessageHuman

-- | The human message.
humanMessageHuman :: HumanModule.HumanMessage
humanMessageHuman =
  HumanModule.HumanMessage
    (Base.BaseMessage
      { Base.messageContent = Base.TextContent "Hi"
      , Base.messageAdditionalKwargs = Map.empty
      , Base.messageResponseMetadata = Map.empty
      , Base.messageName = Just "bob"
      , Base.messageId = Just "m1"
      }
    )

-- | The tool message wrapped in the union.
toolMessage :: Message
toolMessage = MessageTool toolMessageTool

-- | The tool message with the call identifier and a success status.
toolMessageTool :: ToolModule.ToolMessage
toolMessageTool =
  ToolModule.ToolMessage
    { ToolModule.toolMessageBase =
        Base.BaseMessage
          { Base.messageContent = Base.TextContent "42"
          , Base.messageAdditionalKwargs = Map.empty
          , Base.messageResponseMetadata = Map.empty
          , Base.messageName = Just "tool"
          , Base.messageId = Just "m4"
          }
    , ToolModule.toolMessageCallId = "call_1"
    , ToolModule.toolMessageArtifact = Nothing
    , ToolModule.toolMessageStatus = MessageSuccess
    }

-- | The tool call the AI message would carry.
aiCall :: ToolCall
aiCall = ToolModule.toolCall (Just "call_1") "search" (object ["q" .= ("haskell" :: Text)])
