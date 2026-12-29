{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.ToolNodeSpec (spec) where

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
import LangGraph.Prebuilt.Tool
import LangGraph.Prebuilt.ToolNode
import LangGraph.Runtime (defaultRuntime)
import LangGraph.Types (Command (..), CommandTarget (..), Goto (..))
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)

-- | A tool that prints @some_val - some_other_val@ under the given name.
fooTool :: Text -> Tool
fooTool name =
  mkTool name "formats its arguments" (object ["type" .= String "object"]) [] $ \_ args ->
    pure (Right (ToolText (render args)))
  where
    render (Object o) = field "some_val" o <> " - " <> field "some_other_val" o
    render _ = ""
    field k o = case KeyMap.lookup (Key.fromText k) o of
      Just (String t) -> t
      Just (Number n) -> Text.pack (show (round n :: Integer))
      _ -> ""

args1 :: Value
args1 = object ["some_val" .= (1 :: Int), "some_other_val" .= String "foo"]

assistant :: [(Text, Text)] -> Message
assistant calls =
  MessageAI
    ( newAIMessage
        (emptyBaseMessage (TextContent ""))
        [ToolMsg.toolCall (Just i) n args1 | (i, n) <- calls]
        []
        Nothing
    )

twoCalls :: Message
twoCalls = assistant [("some 0", "tool1"), ("some 1", "tool2")]

node :: ToolNode
node = mkToolNode [fooTool "tool1", fooTool "tool2"]

toMessages :: ToolNodeOutput -> [Message]
toMessages (OutputList outs) = [m | ToolOutputMessage m <- outs]
toMessages (OutputMapping _ ms) = ms
toMessages (OutputUpdates ups) = [m | UpdateMessage _ m <- ups]

-- | The only element of a list, or a test failure.
single :: [a] -> IO a
single [x] = pure x
single xs = fail ("expected one element, got " <> show (length xs))

-- | The tests of the tool node execution core.
spec :: Spec
spec = describe "LangGraph.Prebuilt.ToolNode" $ do
  it "two tool calls run and return in order" $ do
    out <- runToolNode node defaultRuntime (InputMapping (object ["messages" .= [messageToValue twoCalls]]))
    let ms = toMessages out
    map messageToolCallId ms `shouldBe` [Just "some 0", Just "some 1"]
    map messageName ms `shouldBe` [Just "tool1", Just "tool2"]
    map messageText ms `shouldBe` ["1 - foo", "1 - foo"]
    map messageStatus ms `shouldBe` [Just MessageSuccess, Just MessageSuccess]
  it "the output shape follows the input shape" $ do
    asMapping <- runToolNode node defaultRuntime (InputMapping (object ["messages" .= [messageToValue twoCalls]]))
    asList <- runToolNode node defaultRuntime (InputMessages [twoCalls])
    asState <- runToolNode node defaultRuntime (InputState (object ["messages" .= [messageToValue twoCalls]]))
    asCalls <- runToolNode node defaultRuntime (InputToolCalls [ToolMsg.toolCall (Just "c") "tool1" args1])
    asMapping `shouldSatisfy` isMapping
    asState `shouldSatisfy` isMapping
    asCalls `shouldSatisfy` isMapping
    asList `shouldSatisfy` isList
  it "reads the messages under a custom key" $ do
    out <- runToolNode node {toolNodeMessagesKey = "history"} defaultRuntime (InputMapping (object ["history" .= [messageToValue twoCalls]]))
    out `shouldSatisfy` (\o -> case o of OutputMapping "history" _ -> True; _ -> False)
  it "refuses input without a message or without an assistant message" $ do
    r1 <- try (runToolNode node defaultRuntime (InputMessages []))
    r1 `shouldBe` Left (ToolNodeError "No message found in input")
    r3 <- try (runToolNode node defaultRuntime (InputMessages [toolMsg "z"]))
    r3 `shouldBe` Left (ToolNodeError "No AIMessage found in input")
    r2 <- try (runToolNode node defaultRuntime (InputMapping (object ["other" .= ([] :: [Int])])))
    r2 `shouldBe` Left (ToolNodeError "No message found in input")
  it "reports an unknown tool by name, in registration order" $ do
    out <- runToolNode node defaultRuntime (InputMessages [assistant [("x", "tool3")]])
    m <- single (toMessages out)
    messageText m `shouldBe` "Error: tool3 is not a valid tool, try one of [tool1, tool2]."
    messageToolCallId m `shouldBe` Just "x"
    messageStatus m `shouldBe` Just MessageStatusError
  it "turns invalid arguments into an error tool message and lets a raising tool propagate" $ do
    let bad = (fooTool "tool1") {toolCall = \_ _ -> pure (Left (ToolInvalidArguments "bad arg"))}
        boom = (fooTool "tool1") {toolCall = \_ _ -> pure (Left (ToolRaised "ValueError" "boom"))}
    out <- runToolNode (mkToolNode [bad]) defaultRuntime (InputMessages [assistant [("a", "tool1")]])
    m <- single (toMessages out)
    messageStatus m `shouldBe` Just MessageStatusError
    messageText m `shouldSatisfy` Text.isInfixOf "bad arg"
    r <- try (runToolNode (mkToolNode [boom]) defaultRuntime (InputMessages [assistant [("a", "tool1")]]))
    r `shouldBe` Left (ToolFailureException "tool1" (ToolRaised "ValueError" "boom"))
  it "catching everything returns error messages" $ do
    let failing f = (fooTool "tool1") {toolCall = \_ _ -> pure (Left f)}
        run policy f ids =
          runToolNode
            (mkToolNode [failing f]) {toolNodeErrors = policy}
            defaultRuntime
            (InputMessages [assistant [(i, "tool1") | i <- ids]])
        failures = [ToolRaised "ValueError" "boom", ToolRaised "ToolException" "bang", ToolInvalidArguments "bad arg"]
    outs <- mapM (\(i, f) -> run ToolErrorsAll f [i] >>= single . toMessages) (zip ["c1", "c2", "c3"] failures)
    map messageToolCallId outs `shouldBe` [Just "c1", Just "c2", Just "c3"]
    map messageStatus outs `shouldBe` replicate 3 (Just MessageStatusError)
    messageText (outs !! 0) `shouldBe` "Error: ValueError(boom)\n Please fix your mistakes."
    messageText (outs !! 1) `shouldSatisfy` Text.isInfixOf "ToolException(bang)"
    messageText (outs !! 2) `shouldSatisfy` Text.isInfixOf "bad arg"
    messageText (outs !! 2) `shouldSatisfy` Text.isInfixOf "tool1"
  it "applies the fixed text, listed types, handler and none policies" $ do
    let failing f = (fooTool "tool1") {toolCall = \_ _ -> pure (Left f)}
        run policy f =
          runToolNode
            (mkToolNode [failing f]) {toolNodeErrors = policy}
            defaultRuntime
            (InputMessages [assistant [("k", "tool1")]])
        raised = ToolRaised "ValueError" "boom"
    t <- run (ToolErrorsText "fixed") raised >>= single . toMessages
    messageText t `shouldBe` "fixed"
    messageToolCallId t `shouldBe` Just "k"
    messageStatus t `shouldBe` Just MessageStatusError
    ty <- run (ToolErrorsTypes ["ValueError"]) raised >>= single . toMessages
    messageText ty `shouldSatisfy` Text.isInfixOf "boom"
    other <- try (run (ToolErrorsTypes ["KeyError"]) raised)
    other `shouldBe` Left (ToolFailureException "tool1" raised)
    h <- run (ToolErrorsHandler (\f -> "handled " <> Text.pack (show f))) raised >>= single . toMessages
    messageText h `shouldSatisfy` Text.isPrefixOf "handled "
    messageStatus h `shouldBe` Just MessageStatusError
    none <- try (run ToolErrorsNone raised)
    none `shouldBe` Left (ToolFailureException "tool1" raised)
    noneArgs <- try (run ToolErrorsNone (ToolInvalidArguments "x"))
    noneArgs `shouldBe` Left (ToolFailureException "tool1" (ToolInvalidArguments "x"))
  it "renders a structured result as JSON text" $ do
    let t = (fooTool "tool1") {toolCall = \_ _ -> pure (Right (ToolJson (object ["a" .= (1 :: Int)])))}
    out <- runToolNode (mkToolNode [t]) defaultRuntime (InputMessages [assistant [("a", "tool1")]])
    map messageText (toMessages out) `shouldBe` ["{\"a\":1}"]
  it "accepts a command carrying exactly one tool message and keeps it beside messages" $ do
    let cmdTool = (fooTool "tool1") {toolCall = \_ _ -> pure (Right (ToolCommand (updateWith "a")))}
        updateWith cid =
          Command
            { commandGraph = Nothing
            , commandUpdate = Just (object ["messages" .= [messageToValue (toolMsg cid)], "n" .= (1 :: Int)])
            , commandResume = Nothing
            , commandGoto = GotoNodes []
            }
    out <- runToolNode (mkToolNode [cmdTool, fooTool "tool2"]) defaultRuntime
      (InputMapping (object ["messages" .= [messageToValue (assistant [("a", "tool1"), ("b", "tool2")])]]))
    case out of
      OutputUpdates [UpdateCommand c, UpdateMessage "messages" m] -> do
        messageToolCallId m `shouldBe` Just "b"
        fmap (const ()) (commandUpdate c) `shouldBe` Just ()
        commandUpdate c `shouldSatisfy` maybe False (hasNamedToolMessage "tool1")
      _ -> fail ("unexpected output: " <> show out)
  it "refuses a command whose update has no matching tool message, unless it targets the parent" $ do
    let mk g cid = (fooTool "tool1")
          { toolCall = \_ _ -> pure (Right (ToolCommand Command
              { commandGraph = g
              , commandUpdate = Just (object ["messages" .= [messageToValue (toolMsg cid)]])
              , commandResume = Nothing
              , commandGoto = GotoNodes []
              }))
          }
    r <- try (runToolNode (mkToolNode [mk Nothing "other"]) defaultRuntime (InputMessages [assistant [("a", "tool1")]]))
    r `shouldSatisfy` isLeftNodeError
    ok <- runToolNode (mkToolNode [mk (Just ParentGraph) "other"]) defaultRuntime (InputMessages [assistant [("a", "tool1")]])
    ok `shouldSatisfy` isList
  where
    isMapping o = case o of OutputMapping _ _ -> True; _ -> False
    isList o = case o of OutputList _ -> True; _ -> False
    isLeftNodeError :: Either ToolNodeError ToolNodeOutput -> Bool
    isLeftNodeError = either (const True) (const False)
    toolMsg cid =
      MessageTool
        ( ToolMsg.ToolMessage
            { ToolMsg.toolMessageBase = emptyBaseMessage (TextContent "done")
            , ToolMsg.toolMessageCallId = cid
            , ToolMsg.toolMessageArtifact = Nothing
            , ToolMsg.toolMessageStatus = MessageSuccess
            }
        )
    hasNamedToolMessage name update = case update of
      Object o | Just (Array xs) <- KeyMap.lookup "messages" o ->
        any (\x -> case x of Object m -> contains name (Object m); _ -> False) xs
      _ -> False
    contains name v = Text.isInfixOf name (Text.pack (show v))
