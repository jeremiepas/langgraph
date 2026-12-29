{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.AgentSpec (spec) where

import Data.Aeson (object)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , ToolCall (..)
  , messageText
  )
import LangGraph.Prebuilt.Agent
import LangGraph.Prebuilt.Model (Prompt (..), chatInvoke, scriptedModel)
import LangGraph.Runtime (defaultRuntime)
import Test.Hspec (Spec, describe, it, shouldBe, shouldReturn, shouldSatisfy, shouldThrow)

human :: Text -> Message
human t = MessageHuman (HumanMessage (emptyBaseMessage (TextContent t)))

ai :: Text -> [ToolCall] -> Message
ai t calls = MessageAI (newAIMessage (emptyBaseMessage (TextContent t)) calls [] Nothing)

call :: Text -> ToolCall
call i = ToolCall (Just i) "tool1" (object []) (Just "tool_call")

toolResult :: Text -> Message
toolResult i =
  MessageTool (ToolMessage (emptyBaseMessage (TextContent "ok")) i Nothing MessageSuccess)

-- | The tests of prompt assembly and the chat-history check.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Agent" $ do
  it "a text prompt becomes a system message" $ do
    let model = scriptedModel (\ms -> ai (Text.intercalate "-" (map messageText ms)) [])
    input <- assemblePrompt (Just (PromptText "Foo")) [human "hi?"]
    reply <- chatInvoke model input defaultRuntime
    map messageText input `shouldBe` ["Foo", "hi?"]
    messageText reply `shouldBe` "Foo-hi?"
  it "no prompt passes the messages unchanged" $
    assemblePrompt Nothing [human "hi?"] `shouldReturn` [human "hi?"]
  it "a message prompt and a function prompt are applied" $ do
    assemblePrompt (Just (PromptMessage (human "p"))) [human "a"]
      `shouldReturn` [human "p", human "a"]
    assemblePrompt (Just (PromptFunction (pure . reverse))) [human "a", human "b"]
      `shouldReturn` [human "b", human "a"]
  it "a prompt of an unsupported shape is refused by name" $
    assemblePrompt (Just (PromptUnsupported "Widget")) []
      `shouldThrow` \(AgentError m) -> "Widget" `Text.isInfixOf` m
  it "a tool call without a result is refused" $ do
    let history = [human "hi", ai "" [call "c1", call "c2"], toolResult "c2"]
    chatHistoryError history `shouldSatisfy` maybe False ("c1" `Text.isInfixOf`)
    validateChatHistory history `shouldThrow` \(AgentError m) -> "c1" `Text.isInfixOf` m
    modelInput Nothing history `shouldThrow` \(AgentError _) -> True
  it "a history with every result passes" $ do
    let history = [ai "" [call "c1"], toolResult "c1"]
    chatHistoryError history `shouldSatisfy` not . isJust
    validateChatHistory history `shouldReturn` ()
  it "only the first three unmatched calls are named" $ do
    let history = [ai "" (map call ["a1", "a2", "a3", "a4"])]
    chatHistoryError history `shouldSatisfy` maybe False (\m -> "a3" `Text.isInfixOf` m && not ("a4" `Text.isInfixOf` m))
