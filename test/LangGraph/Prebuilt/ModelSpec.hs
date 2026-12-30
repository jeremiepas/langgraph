{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.ModelSpec (spec) where

import Data.Aeson (Value (..), object)
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangGraph.Graph.Message (Message (..), messageText, messageToolCalls)
import LangGraph.Prebuilt.Model
import LangGraph.Prebuilt.Tool (ToolResult (..), mkTool)
import LangGraph.Runtime (defaultRuntime)
import Test.Hspec (Spec, describe, it, shouldBe)

human :: Message
human = MessageHuman (HumanMessage (emptyBaseMessage (TextContent "hi?")))

ai :: Message -> Message
ai m = MessageAI (newAIMessage (emptyBaseMessage (TextContent (messageText m))) [] [] Nothing)

-- | The tests of the chat model port.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Model" $ do
  it "a scripted model drives a run" $ do
    let model = scriptedModel (ai . last)
    reply <- chatInvoke model [human] defaultRuntime
    messageText reply `shouldBe` "hi?"
  it "binding tools is optional" $ do
    let model = scriptedModel (ai . last)
        tool = mkTool "t" "d" (object []) [] (\_ _ -> pure (Right (ToolText "")))
    plain <- chatInvoke model [human] defaultRuntime
    bound <- chatInvoke (chatBindTools model [tool]) [human] defaultRuntime
    messageToolCalls plain `shouldBe` []
    bound `shouldBe` plain
  it "produces a structured response" $ do
    let model = mkChatModel (\_ _ -> pure human) (\_ _ _ -> pure (String "ok"))
    r <- chatStructured model Null [human] defaultRuntime
    r `shouldBe` String "ok"
