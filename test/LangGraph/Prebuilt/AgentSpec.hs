{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.AgentSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Foldable (toList)
import Data.Maybe (isJust)
import LangChain.Core.Messages (messageFromValue, messageToValue)
import LangGraph.Channels.Declare (StateSpec, assembleState, mkStateSpec, stepChannels)
import LangGraph.Graph.Message (MessagesState (..), MessagesUpdate (..), Role (..), messageRole, messagesState)
import LangGraph.Graph.Schema
  ( GraphSchema
  , ManagedValueSpec (..)
  , mkGraphSchema
  , schemaStateSpec
  , withManaged
  , withStateCodec
  )
import LangGraph.Graph.State (CompiledBranch (..), CompiledGraph (..), CompiledNode (..), runBranch, wireStateNode)
import LangGraph.Prebuilt.Tool (Tool (..), ToolResult (..), mkTool)
import LangGraph.Types (ChannelUpdate (..))
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage, setMessageName)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangChain.Core.Messages.Tool (ToolMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessageStatus (..)
  , ToolCall (..)
  , messageText
  )
import LangGraph.Prebuilt.Agent
import LangGraph.Prebuilt.Model (Prompt (..), chatInvoke, mkChatModel, scriptedModel)
import LangGraph.Runtime (defaultRuntime)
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

-- | The messages schema with the remaining-steps managed field and a codec.
agentSchemaOk :: GraphSchema MessagesState MessagesUpdate ()
agentSchemaOk =
  withStateCodec
    (\(MessagesState ms) -> object ["messages" .= map messageToValue ms])
    decodeUpdate
    (withManaged "remaining_steps" RemainingStepsSpec messagesState)
  where
    decodeUpdate v = case v of
      Object o -> case KeyMap.lookup "messages" o of
        Just (Array xs) ->
          maybe
            (Left "bad message")
            (Right . MessagesUpdate . Just . (: []) . ChannelUpdateValue)
            (mapM messageFromValue (toList xs))
        _ -> Right (MessagesUpdate Nothing)
      _ -> Left "not an object"

-- | A schema that declares no field at all.
emptySchema :: GraphSchema () () ()
emptySchema = mkGraphSchema (mkStateSpec () []) []

-- | The error of a refused build, or a test failure.
refused :: Either AgentError a -> IO Text
refused = either (\(AgentError m) -> pure m) (const (expectationFailure "expected an error" >> fail "none"))

-- | The state after a human message was written.
startWith :: Text -> IO (StateSpec MessagesState MessagesUpdate)
startWith t =
  either (fail . show) (pure . fst) $
    stepChannels (schemaStateSpec agentSchemaOk) (MessagesUpdate (Just [ChannelUpdateValue [human t]]))

-- | Run the compiled @agent@ node on a state spec and read the final state.
runAgentNode
  :: CompiledGraph MessagesState MessagesUpdate ()
  -> StateSpec MessagesState MessagesUpdate
  -> IO MessagesState
runAgentNode cg sp = case lookup "agent" (cgNodes cg) >>= wireStateNode agentSchemaOk . cnNode of
  Nothing -> fail "no agent node"
  Just wired -> wired sp >>= either (fail . show) (pure . assembleState . fst)

-- | The tests of the agent builder, prompt assembly and the chat-history check.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Agent" $ do
  it "no prompt and no tools" $ do
    let model = scriptedModel (\ms -> ai (messageText (last ms)) [])
        opts = agentOptions model [] agentSchemaOk messagesStateMessages
    cg <- either (fail . show) pure (createReactAgent opts)
    map fst (cgNodes cg) `shouldBe` ["agent"]
    start <- startWith "hi?"
    MessagesState final <- runAgentNode cg start
    map messageText final `shouldBe` ["hi?", "hi?"]
    map messageRole final `shouldBe` [Human, Assistant]
  it "a text prompt feeds the agent node" $ do
    let model = scriptedModel (\ms -> ai (Text.intercalate "-" (map messageText ms)) [])
        opts = (agentOptions model [] agentSchemaOk messagesStateMessages) {agentPrompt = Just (PromptText "Foo")}
    cg <- either (fail . show) pure (createReactAgent opts)
    start <- startWith "hi?"
    MessagesState final <- runAgentNode cg start
    map messageText final `shouldBe` ["hi?", "Foo-hi?"]
  it "a response format requires structured_response" $ do
    let model = scriptedModel (const (ai "x" []))
        opts = (agentOptions model [] agentSchemaOk messagesStateMessages) {agentResponseFormat = Just (object [])}
    refused (createReactAgent opts) >>= (`shouldSatisfy` Text.isInfixOf "structured_response")
  it "an error names each missing state key" $ do
    let model = scriptedModel (const (ai "x" []))
    msg <- refused (createReactAgent (agentOptions model [] emptySchema (const [])))
    msg `shouldSatisfy` Text.isInfixOf "messages"
    msg `shouldSatisfy` Text.isInfixOf "remaining_steps"
    msg `shouldSatisfy` (not . Text.isInfixOf "structured_response")
    only <- refused (createReactAgent (agentOptions model [] messagesState messagesStateMessages))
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
  it "a history with every result passes" $ do
    let history = [ai "" [call "c1"], toolResult "c1"]
    chatHistoryError history `shouldSatisfy` not . isJust
    validateChatHistory history `shouldReturn` ()
  it "only the first three unmatched calls are named" $ do
    let history = [ai "" (map call ["a1", "a2", "a3", "a4"])]
    chatHistoryError history `shouldSatisfy` maybe False (\m -> "a3" `Text.isInfixOf` m && not ("a4" `Text.isInfixOf` m))
  describe "the tool-calling loop" $ do
    let echoTool name direct =
          (mkTool name "echo" (object []) [] (\_ _ -> pure (Right (ToolText (name <> "-out")))))
            { toolReturnDirect = direct
            }
        callOf n i = ToolCall (Just i) n (object []) (Just "tool_call")
        model = scriptedModel (const (ai "x" []))
        build version tools =
          either (fail . show) pure $
            createReactAgent ((agentOptions model tools agentSchemaOk messagesStateMessages) {agentVersion = version})
        stateOf ms =
          either (fail . show) (pure . fst) $
            stepChannels (schemaStateSpec agentSchemaOk) (MessagesUpdate (Just [ChannelUpdateValue ms]))
        routeOf cg src ms = do
          sp <- stateOf ms
          case [cbSpec b | b <- cgBranches cg, cbSource b == src] of
            [b] -> runBranch b (assembleState sp) >>= either (fail . show) pure
            _ -> fail "no branch"
        runNode cg name ms = do
          sp <- stateOf ms
          case lookup name (cgNodes cg) >>= wireStateNode agentSchemaOk . cnNode of
            Nothing -> fail "no node"
            Just wired -> wired sp >>= either (fail . show) (pure . assembleState . fst)
        calls2 = [human "go", ai "" [callOf "tool1" "c1", callOf "tool2" "c2"]]
    it "the v2 route schedules one task per tool call" $ do
      cg <- build "v2" [echoTool "tool1" False, echoTool "tool2" False]
      map fst (cgNodes cg) `shouldBe` ["agent", "tools"]
      routeOf cg "agent" calls2 `shouldReturn` ["tools", "tools"]
    it "the v1 route schedules the tool node once" $ do
      cg <- build "v1" [echoTool "tool1" False, echoTool "tool2" False]
      routeOf cg "agent" calls2 `shouldReturn` ["tools"]
    it "a plain answer ends the run" $ do
      cg <- build "v2" [echoTool "tool1" False]
      routeOf cg "agent" [human "go", ai "done" []] `shouldReturn` ["__end__"]
    it "the tool node answers every call in call order and loops back" $ do
      cg <- build "v1" [echoTool "tool1" False, echoTool "tool2" False]
      MessagesState out <- runNode cg "tools" calls2
      map messageText out `shouldBe` ["go", "", "tool1-out", "tool2-out"]
      cgStartWrites cg `shouldBe` ["branch:to:agent"]
      (cnWrites <$> lookup "tools" (cgNodes cg)) `shouldBe` Just ["branch:to:agent"]
    it "a tool that returns directly ends the run" $ do
      cg <- build "v2" [echoTool "tool1" True, echoTool "tool2" False]
      let named n i t = MessageTool (ToolMessage (setMessageName (Just n) (emptyBaseMessage (TextContent t))) i Nothing MessageSuccess)
      routeOf cg "tools" (calls2 ++ [named "tool1" "c1" "o"]) `shouldReturn` ["__end__"]
      routeOf cg "tools" (calls2 ++ [named "tool2" "c2" "o"]) `shouldReturn` ["agent"]
    it "hooks run before and after the model" $ do
      let hook = const (pure (object []))
          opts =
            (agentOptions model [echoTool "tool1" False] agentSchemaOk messagesStateMessages)
              { agentPreModelHook = Just hook
              , agentPostModelHook = Just hook
              }
      cg <- either (fail . show) pure (createReactAgent opts)
      map fst (cgNodes cg) `shouldBe` ["agent", "pre_model_hook", "post_model_hook", "tools"]
      cgStartWrites cg `shouldBe` ["branch:to:pre_model_hook"]
      map cbSource (cgBranches cg) `shouldBe` ["post_model_hook"]
      (cnWrites <$> lookup "tools" (cgNodes cg)) `shouldBe` Just ["branch:to:pre_model_hook"]
    it "an unsupported version is refused" $ do
      msg <- refused (createReactAgent ((agentOptions model [] agentSchemaOk messagesStateMessages) {agentVersion = "v3"}))
      msg `shouldSatisfy` Text.isInfixOf "v1"
      msg `shouldSatisfy` Text.isInfixOf "v2"
  describe "limits, structured response and compile options" $ do
    let respSchema =
          withStateCodec
            (\(MessagesState ms) -> object ["messages" .= map messageToValue ms])
            decodeResp
            ( withManaged "structured_response" RemainingStepsSpec
                (withManaged "remaining_steps" RemainingStepsSpec messagesState)
            )
        decodeResp v = case v of
          Object o -> case (KeyMap.lookup "structured_response" o, KeyMap.lookup "messages" o) of
            (Just (Object r), _) -> case KeyMap.lookup "temperature" r of
              Just (Number n) ->
                Right (MessagesUpdate (Just [ChannelUpdateValue [human ("structured:" <> Text.pack (show (truncate n :: Int)))]]))
              _ -> Left "no temperature"
            (_, Just (Array xs)) ->
              maybe (Left "bad message") (Right . MessagesUpdate . Just . (: []) . ChannelUpdateValue) (mapM messageFromValue (toList xs))
            _ -> Right (MessagesUpdate Nothing)
          _ -> Left "not an object"
        failing = mkChatModel (\_ _ -> fail "the model must not be called") (\_ _ _ -> pure Null)
        exchange = [human "weather?", ai "" [call "c1"], toolResult "c1", ai "sunny" []]
        runIn schema name ms cg = do
          sp <- either (fail . show) (pure . fst) $
            stepChannels (schemaStateSpec schema) (MessagesUpdate (Just [ChannelUpdateValue ms]))
          case lookup name (cgNodes cg) >>= wireStateNode schema . cnNode of
            Nothing -> fail "no node"
            Just wired -> wired sp >>= either (fail . show) (pure . assembleState . fst)
    it "a structured response is stored" $ do
      let model = mkChatModel (\_ _ -> pure (ai "sunny" [])) (\_ _ _ -> pure (object ["temperature" .= (75 :: Int)]))
          opts = (agentOptions model [] respSchema messagesStateMessages) {agentResponseFormat = Just (object [])}
      cg <- either (fail . show) pure (createReactAgent opts)
      map fst (cgNodes cg) `shouldBe` ["agent", "generate_structured_response"]
      MessagesState out <- runIn respSchema "generate_structured_response" exchange cg
      length out `shouldBe` 5
      map messageText (take 4 out) `shouldBe` map messageText exchange
      messageText (last out) `shouldBe` "structured:75"
    it "a state below the step limit does not call the model" $ do
      let opts = (agentOptions failing [] agentSchemaOk messagesStateMessages) {agentRemainingSteps = const 0}
      cg <- either (fail . show) pure (createReactAgent opts)
      MessagesState out <- runIn agentSchemaOk "agent" [human "hi"] cg
      map messageText out `shouldBe` ["hi", needMoreSteps]
    it "a reply with tool calls on the last step is replaced by the notice" $ do
      let model = scriptedModel (const (ai "" [call "c1"]))
          opts = (agentOptions model [] agentSchemaOk messagesStateMessages) {agentRemainingSteps = const 1}
      cg <- either (fail . show) pure (createReactAgent opts)
      MessagesState out <- runIn agentSchemaOk "agent" [human "hi"] cg
      map messageText out `shouldBe` ["hi", needMoreSteps]
    it "the compile options are carried and interrupts are checked" $ do
      let model = scriptedModel (const (ai "x" []))
          opts =
            (agentOptions model [] agentSchemaOk messagesStateMessages)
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
