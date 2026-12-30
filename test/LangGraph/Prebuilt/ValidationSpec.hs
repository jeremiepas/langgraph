{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.ValidationSpec (spec) where

import Control.Exception (try)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Text qualified as Text
import LangChain.Core.Messages (messageToValue)
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.Tool qualified as ToolMsg
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , messageName
  , messageStatus
  , messageText
  , messageToolCallId
  )
import LangGraph.Prebuilt.ToolNode (ToolNodeInput (..), ToolNodeOutput (..), ToolOutput (..))
import LangGraph.Prebuilt.Validation
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)

-- | A validator that only accepts @{a = 37}@.
selectNumber :: Validator
selectNumber = Validator $ \args -> pure $ case args of
  Object o | Just (Number 37) <- KeyMap.lookup (Key.fromText "a") o -> Right args
  _ -> Left "Only 37 is allowed"

assistantCalling :: Text -> [(Text, Int)] -> Message
assistantCalling name calls =
  MessageAI
    ( newAIMessage
        (emptyBaseMessage (TextContent ""))
        [ToolMsg.toolCall (Just i) name (object ["a" .= a]) | (i, a) <- calls]
        []
        Nothing
    )

assistant :: [(Text, Int)] -> Message
assistant = assistantCalling "SelectNumber"

validators :: [(Text, Validator)]
validators = [("SelectNumber", selectNumber)]

messagesOf :: ToolNodeOutput -> [Message]
messagesOf (OutputList outs) = [m | ToolOutputMessage m <- outs]
messagesOf (OutputMapping _ ms) = ms
messagesOf (OutputUpdates _) = []

toolReply :: Message
toolReply =
  MessageTool
    ToolMsg.ToolMessage
      { ToolMsg.toolMessageBase = emptyBaseMessage (TextContent "r")
      , ToolMsg.toolMessageCallId = "c"
      , ToolMsg.toolMessageArtifact = Nothing
      , ToolMsg.toolMessageStatus = MessageSuccess
      }

-- | The tests of the validation node.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Validation" $ do
  it "a valid call returns the validated arguments" $ do
    out <- validationNode defaultValidationOptions validators (InputMessages [assistant [("call-1", 37)]])
    case out of
      OutputList [ToolOutputMessage m] -> do
        messageText m `shouldBe` "{\"a\":37}"
        messageToolCallId m `shouldBe` Just "call-1"
        messageStatus m `shouldBe` Just MessageSuccess
      _ -> fail "expected one tool message in a list"
  it "an invalid call returns the validator's error" $ do
    out <- validationNode defaultValidationOptions validators (InputMessages [assistant [("call-2", 12)]])
    case messagesOf out of
      [m] -> do
        messageToolCallId m `shouldBe` Just "call-2"
        messageStatus m `shouldBe` Just MessageStatusError
        messageText m `shouldSatisfy` Text.isInfixOf "Only 37 is allowed"
        messageName m `shouldBe` Just "SelectNumber"
      _ -> fail "expected one message"
  it "results follow call order and a mapping input gives a mapping" $ do
    let input = InputMapping (object ["messages" .= [messageToValue (assistant [("c1", 12), ("c2", 37), ("c3", 1)])]])
    out <- validationNode defaultValidationOptions validators input
    case out of
      OutputMapping "messages" ms -> map messageToolCallId ms `shouldBe` [Just "c1", Just "c2", Just "c3"]
      _ -> fail "expected a mapping"
  it "an unknown tool name is refused by name" $ do
    r <- try (validationNode defaultValidationOptions validators (InputMessages [assistantCalling "Ghost" [("x", 1)]]))
    case r of
      Left (ValidationError t) -> t `shouldSatisfy` Text.isInfixOf "Ghost"
      Right _ -> fail "expected an error"
  it "a last message that is not an assistant message is refused" $ do
    r <- try (validationNode defaultValidationOptions validators (InputMessages [assistant [("c", 37)], toolReply]))
    case r of
      Left (ValidationError t) -> t `shouldSatisfy` Text.isInfixOf "No tool calls found"
      Right _ -> fail "expected an error"
  it "a custom node name is reported" $ do
    let opts = defaultValidationOptions {validationNodeName = "checker"}
    r <- try (validationNode opts validators (InputMessages [assistantCalling "Ghost" [("x", 1)]]))
    case r of
      Left (ValidationError t) -> t `shouldSatisfy` Text.isInfixOf "[checker]"
      Right _ -> fail "expected an error"
  it "a custom error formatter is used" $ do
    let opts = defaultValidationOptions {validationFormatError = \e _ -> "custom: " <> e}
    out <- validationNode opts validators (InputMessages [assistant [("c", 1)]])
    map messageText (messagesOf out) `shouldBe` ["custom: Only 37 is allowed"]
