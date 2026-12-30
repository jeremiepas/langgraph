{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.AgentSpec (spec) where

import Control.Concurrent.MVar (modifyMVar_, newMVar, readMVar)
import Data.Aeson (Value (..), object, (.=))
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages (messageToValue)
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage, setMessageName)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , Role (..)
  , ToolCall (..)
  , messageRole
  , messageText
  , messagesState
  )
import LangGraph.Graph.Run (GraphResult (..), newGraphSaver)
import LangGraph.Graph.State (CompiledGraph (..))
import LangGraph.Graph.Schema (GraphSchema, mkGraphSchema)
import LangGraph.Channels.Declare (mkStateSpec)
import LangGraph.Prebuilt.Agent
import LangGraph.Prebuilt.Model
  ( AgentState (..)
  , AgentStateWithResponse (..)
  , Prompt (..)
  , chatInvoke
  , mkChatModel
  , scriptedModel
  )
import LangGraph.Prebuilt.Tool (InjectedArg (..), Tool (..), ToolContext (..), ToolResult (..), mkTool)
import LangGraph.Runtime (defaultRuntime)
import LangGraph.Store.Base (Store (..))
import LangGraph.Types (Command (..), Goto (..), Runtime (..))
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe, shouldReturn, shouldSatisfy, shouldThrow)

human :: Text -> Message
human t = MessageHuman (HumanMessage (emptyBaseMessage (TextContent t)))

ai :: Text -> [ToolCall] -> Message
ai t calls = MessageAI (newAIMessage (emptyBaseMessage (TextContent t)) calls [] Nothing)

call :: Text -> ToolCall
call i = ToolCall (Just i) "tool1" (object []) (Just "tool_call")

toolResult :: Text -> Message
toolResult i =
  MessageTool (ToolMessage (emptyBaseMessage (TextContent "ok")) i Nothing MessageSuccess)

-- | A schema that declares no field at all.
emptySchema :: GraphSchema () () ()
emptySchema = mkGraphSchema (mkStateSpec () []) []

-- | The error of a refused build, or a test failure.
refused :: Either AgentError a -> IO Text
refused = either (\(AgentError m) -> pure m) (const (expectationFailure "expected an error" >> fail "none"))

-- | The input of a run: the given messages as an update of the state.
inputOf :: [Message] -> Value
inputOf ms = object ["messages" .= map messageToValue ms]

-- | Compile and run an agent in a fresh thread.
runWith :: AgentOptions s u c -> [Message] -> IO s
runWith opts ms = do
  ca <- either (fail . show) pure (compileAgent opts)
  graphState <$> runAgent "thread" ca (inputOf ms)

-- | The tests of the agent builder, prompt assembly and the chat-history check,
-- and the runs of the compiled agent.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Agent" $ do
  it "no prompt and no tools" $ do
    let model = scriptedModel (\ms -> ai (messageText (last ms)) [])
    cg <- either (fail . show) pure (createReactAgent (agentStateOptions model []))
    map fst (cgNodes cg) `shouldBe` ["agent"]
    final <- agentMessages <$> runWith (agentStateOptions model []) [human "hi?"]
    map messageText final `shouldBe` ["hi?", "hi?"]
    map messageRole final `shouldBe` [Human, Assistant]
  it "message-like input is accepted by a run" $ do
    let model = scriptedModel (\ms -> ai (messageText (last ms)) [])
    ca <- either (fail . show) pure (compileAgent (agentStateOptions model []))
    result <- runAgent "pair" ca (object ["messages" .= [["user", "hi?" :: Text]]])
    map messageText (agentMessages (graphState result)) `shouldBe` ["hi?", "hi?"]
  it "a text prompt feeds the agent node" $ do
    let model = scriptedModel (\ms -> ai (Text.intercalate "-" (map messageText ms)) [])
        opts = (agentStateOptions model []) {agentPrompt = Just (PromptText "Foo")}
    final <- agentMessages <$> runWith opts [human "hi?"]
    map messageText final `shouldBe` ["hi?", "Foo-hi?"]
  it "a response format requires structured_response" $ do
    let model = scriptedModel (const (ai "x" []))
        opts = (agentStateOptions model []) {agentResponseFormat = Just (object [])}
    refused (createReactAgent opts) >>= (`shouldSatisfy` Text.isInfixOf "structured_response")
  it "an error names each missing state key" $ do
    let model = scriptedModel (const (ai "x" []))
    msg <- refused (createReactAgent (agentOptions model [] emptySchema (const [])))
    msg `shouldSatisfy` Text.isInfixOf "messages"
    msg `shouldSatisfy` Text.isInfixOf "remaining_steps"
    msg `shouldSatisfy` (not . Text.isInfixOf "structured_response")
    only <- refused (createReactAgent (agentOptions model [] messagesState (const [])))
    only `shouldSatisfy` Text.isInfixOf "remaining_steps"
    only `shouldSatisfy` (not . Text.isInfixOf "\"messages\"")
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
  it "a run refuses a history with an unmatched tool call" $ do
    let model = scriptedModel (const (ai "x" []))
    runWith (agentStateOptions model []) [human "hi", ai "" [call "c1"]]
      `shouldThrow` \(AgentError m) -> "c1" `Text.isInfixOf` m
  it "a history with every result passes" $ do
    let history = [ai "" [call "c1"], toolResult "c1"]
    chatHistoryError history `shouldSatisfy` not . isJust
    validateChatHistory history `shouldReturn` ()
  it "only the first three unmatched calls are named" $ do
    let history = [ai "" (map call ["a1", "a2", "a3", "a4"])]
    chatHistoryError history `shouldSatisfy` maybe False (\m -> "a3" `Text.isInfixOf` m && not ("a4" `Text.isInfixOf` m))
  describe "the tool-calling loop" $ do
    let callOf n i = ToolCall (Just i) n (object []) (Just "tool_call")
        -- a tool that counts its runs
        counting counter name direct =
          (mkTool name "echo" (object []) [] (\_ _ -> modifyMVar_ counter (pure . (+ 1)) >> pure (Right (ToolText (name <> "-out")))))
            { toolReturnDirect = direct
            }
        -- the model asks for both tools once, then answers
        twoCalls =
          scriptedModel $ \ms -> case last ms of
            m | messageRole m == Human -> ai "" [callOf "tool1" "c1", callOf "tool2" "c2"]
            _ -> ai "done" []
        withVersion version tools = (agentStateOptions twoCalls tools) {agentVersion = version}
    it "the v2 route runs every tool exactly once" $ do
      c1 <- newMVar (0 :: Int)
      c2 <- newMVar (0 :: Int)
      final <- agentMessages <$> runWith (withVersion "v2" [counting c1 "tool1" False, counting c2 "tool2" False]) [human "go"]
      readMVar c1 `shouldReturn` 1
      readMVar c2 `shouldReturn` 1
      map messageText final `shouldBe` ["go", "", "tool1-out", "tool2-out", "done"]
    it "the v1 route runs every tool exactly once" $ do
      c1 <- newMVar (0 :: Int)
      c2 <- newMVar (0 :: Int)
      final <- agentMessages <$> runWith (withVersion "v1" [counting c1 "tool1" False, counting c2 "tool2" False]) [human "go"]
      readMVar c1 `shouldReturn` 1
      readMVar c2 `shouldReturn` 1
      map messageText final `shouldBe` ["go", "", "tool1-out", "tool2-out", "done"]
    it "the v2 route ends the run when a direct tool ran beside a normal one" $ do
      c1 <- newMVar (0 :: Int)
      c2 <- newMVar (0 :: Int)
      final <- agentMessages <$> runWith (withVersion "v2" [counting c1 "tool1" True, counting c2 "tool2" False]) [human "go"]
      map messageText final `shouldBe` ["go", "", "tool1-out", "tool2-out"]
      readMVar c1 `shouldReturn` 1
      readMVar c2 `shouldReturn` 1
    it "the step budget restarts at every invocation of a thread" $ do
      let model = scriptedModel (const (ai "ok" []))
      saver <- newGraphSaver
      ca <- either (fail . show) pure (compileAgent ((agentStateOptions model []) {agentCheckpointer = Just saver}))
      results <- mapM (\_ -> runAgent "long" ca (inputOf [human "again"])) [1 .. 20 :: Int]
      let final = agentMessages (graphState (last results))
      length final `shouldBe` 40
      map messageText final `shouldSatisfy` notElem needMoreSteps
    it "a plain answer ends the run" $ do
      c1 <- newMVar (0 :: Int)
      let model = scriptedModel (const (ai "done" []))
      final <- agentMessages <$> runWith (agentStateOptions model [counting c1 "tool1" False]) [human "go"]
      map messageText final `shouldBe` ["go", "done"]
      readMVar c1 `shouldReturn` 0
    it "a tool that returns directly ends the run" $ do
      c1 <- newMVar (0 :: Int)
      let model = scriptedModel (const (ai "" [callOf "tool1" "c1"]))
      final <- agentMessages <$> runWith (agentStateOptions model [counting c1 "tool1" True]) [human "go"]
      map messageText final `shouldBe` ["go", "", "tool1-out"]
      readMVar c1 `shouldReturn` 1
    it "a tool that is not direct loops back to the model" $ do
      c1 <- newMVar (0 :: Int)
      let model =
            scriptedModel $ \ms -> if length ms > 1 then ai "back" [] else ai "" [callOf "tool1" "c1"]
      final <- agentMessages <$> runWith (agentStateOptions model [counting c1 "tool1" False]) [human "go"]
      map messageText final `shouldBe` ["go", "", "tool1-out", "back"]
    it "hooks run before and after the model" $ do
      let hook name _ = pure (object ["messages" .= [["system", name :: Text]]])
          model = scriptedModel (const (ai "x" []))
          opts =
            (agentStateOptions model [])
              { agentPreModelHook = Just (hook "pre")
              , agentPostModelHook = Just (hook "post")
              }
      final <- agentMessages <$> runWith opts [human "hi"]
      map messageText final `shouldBe` ["hi", "pre", "x", "post"]
    it "an unsupported version is refused" $ do
      msg <- refused (createReactAgent ((agentStateOptions twoCalls []) {agentVersion = "v3"}))
      msg `shouldSatisfy` Text.isInfixOf "v1"
      msg `shouldSatisfy` Text.isInfixOf "v2"
    it "a tool that declares the store receives the store the agent runs with" $ do
      seen <- newMVar Nothing
      let stub = Store {storeBatch = \_ -> pure (Right []), storeSupportsTTL = True, storeTTLConfig = Nothing}
          storeTool =
            mkTool "tool1" "reads the store" (object []) [InjectStore "store"] $ \ctx _ -> do
              modifyMVar_ seen (\_ -> pure (Just (fmap storeSupportsTTL (toolContextStore ctx))))
              pure (Right (ToolText "stored"))
          model = scriptedModel $ \ms -> if length ms > 1 then ai "ok" [] else ai "" [callOf "tool1" "c1"]
      ca <- either (fail . show) pure (compileAgent ((agentStateOptions model [storeTool]) {agentStore = Just stub}))
      result <- runAgent "store" ca (inputOf [human "go"])
      map messageText (agentMessages (graphState result)) `shouldBe` ["go", "", "stored", "ok"]
      readMVar seen `shouldReturn` Just (Just True)
    it "the model receives the store of the run" $ do
      let stub = Store {storeBatch = \_ -> pure (Right []), storeSupportsTTL = True, storeTTLConfig = Nothing}
          model = mkChatModel (\_ rt -> pure (ai (if isJust (runtimeStore rt) then "store" else "no store") [])) (\_ _ _ -> pure Null)
      ca <- either (fail . show) pure (compileAgent ((agentStateOptions model []) {agentStore = Just stub}))
      result <- runAgent "model-store" ca (inputOf [human "go"])
      map messageText (agentMessages (graphState result)) `shouldBe` ["go", "store"]
    it "a tool that returns a command keeps its update and its goto" $ do
      let toolMsg =
            MessageTool
              (ToolMessage (setMessageName (Just "tool1") (emptyBaseMessage (TextContent "commanded"))) "c1" Nothing MessageSuccess)
          cmd =
            Command
              { commandGraph = Nothing
              , commandUpdate = Just (object ["messages" .= [messageToValue toolMsg]])
              , commandResume = Nothing
              , commandGoto = GotoNodes ["agent"]
              }
          commandTool = mkTool "tool1" "returns a command" (object []) [] (\_ _ -> pure (Right (ToolCommand cmd)))
          model = scriptedModel $ \ms -> if length ms > 1 then ai "after" [] else ai "" [callOf "tool1" "c1"]
      final <- agentMessages <$> runWith (agentStateOptions model [commandTool]) [human "go"]
      map messageText final `shouldBe` ["go", "", "commanded", "after"]
  describe "limits, structured response and compile options" $ do
    it "a structured response is stored in structured_response" $ do
      let model =
            mkChatModel
              (\_ _ -> pure (ai "sunny" []))
              (\_ _ _ -> pure (object ["temperature" .= (75 :: Int)]))
          opts = agentResponseOptions model [] (object ["type" .= String "object"])
      cg <- either (fail . show) pure (createReactAgent opts)
      map fst (cgNodes cg) `shouldBe` ["agent", "generate_structured_response"]
      final <- runWith opts [human "weather?", ai "" [call "c1"], toolResult "c1"]
      length (agentRespMessages final) `shouldBe` 4
      map messageText (agentRespMessages final) `shouldBe` ["weather?", "", "ok", "sunny"]
      agentStructuredResponse final `shouldBe` Just (object ["temperature" .= (75 :: Int)])
    it "an agent that loops on tool calls stops with the notice at the step limit" $ do
      c1 <- newMVar (0 :: Int)
      let model = scriptedModel (const (ai "" [ToolCall (Just "loop") "tool1" (object []) (Just "tool_call")]))
          tool = mkTool "tool1" "echo" (object []) [] (\_ _ -> modifyMVar_ c1 (pure . (+ 1)) >> pure (Right (ToolText "o")))
      final <- agentMessages <$> runWith ((agentStateOptions model [tool]) {agentVersion = "v1"}) [human "loop"]
      messageText (last final) `shouldBe` needMoreSteps
      n <- readMVar c1
      n `shouldSatisfy` (> 1)
    it "a state below the step limit does not call the model" $ do
      let failing = mkChatModel (\_ _ -> fail "the model must not be called") (\_ _ _ -> pure Null)
          opts = (agentStateOptions failing []) {agentStepsLeft = const 0}
      final <- agentMessages <$> runWith opts [human "hi"]
      map messageText final `shouldBe` ["hi", needMoreSteps]
    it "a reply with tool calls on the last step is replaced by the notice" $ do
      let model = scriptedModel (const (ai "" [call "c1"]))
          opts = (agentStateOptions model []) {agentStepsLeft = const 1}
      final <- agentMessages <$> runWith opts [human "hi"]
      map messageText final `shouldBe` ["hi", needMoreSteps]
    it "the compile options are carried and interrupts are checked" $ do
      let model = scriptedModel (const (ai "x" []))
          opts =
            (agentStateOptions model [])
              { agentName = Just "weather"
              , agentDebug = True
              , agentInterruptBefore = ["agent"]
              }
      ca <- either (fail . show) pure (compileAgent opts)
      caName ca `shouldBe` Just "weather"
      caDebug ca `shouldBe` True
      caInterruptBefore ca `shouldBe` ["agent"]
      caInterruptAfter ca `shouldBe` []
      isJust (caStore ca) `shouldBe` False
      msg <- refused (compileAgent opts {agentInterruptAfter = ["ghost"]})
      msg `shouldSatisfy` Text.isInfixOf "ghost"
    it "a run pauses before an interrupted node" $ do
      let model = scriptedModel (const (ai "x" []))
          opts = (agentStateOptions model []) {agentInterruptBefore = ["agent"]}
      ca <- either (fail . show) pure (compileAgent opts)
      result <- runAgent "paused" ca (inputOf [human "hi"])
      map messageText (agentMessages (graphState result)) `shouldBe` ["hi"]
