{-# LANGUAGE OverloadedStrings #-}
module LangGraph.PrebuiltIntegrationSpec (spec) where

import Data.Aeson (Value, object, (.=))
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages (messageToValue)
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangGraph.Graph.Message
  ( Message (..)
  , MessagesState (..)
  , Role (..)
  , ToolCall (..)
  , messageRole
  , messageText
  , messagesState
  )
import LangGraph.Graph.Run (GraphResult (..), defaultRunSettings, invokeGraph, newGraphSaver)
import LangGraph.Graph.Schema (schemaEncodeState)
import LangGraph.Graph.State
  ( BranchSpec (..)
  , CompiledBranch (..)
  , CompiledGraph (..)
  , CompiledNode (..)
  , PathMap (..)
  , StateGraphError (..)
  , addConditionalEdges
  , addEdge
  , addNode
  , compileGraph
  , endNode
  , newStateGraph
  , setEntryPoint
  , stateNode
  )
import LangGraph.Prebuilt
  ( AgentState (..)
  , ToolNodeInput (..)
  , ToolNodeOutput (..)
  , ToolResult (..)
  , Tool (toolReturnDirect)
  , agentStateOptions
  , createReactAgent
  , mkTool
  , mkToolNode
  , runToolNode
  , scriptedModel
  , toolsCondition
  )
import LangGraph.Runtime (defaultRuntime)
import Test.Hspec (Spec, describe, it, shouldBe)

human :: Text -> Message
human t = MessageHuman (HumanMessage (emptyBaseMessage (TextContent t)))

ai :: Text -> [ToolCall] -> Message
ai t calls = MessageAI (newAIMessage (emptyBaseMessage (TextContent t)) calls [] Nothing)

callOf :: Text -> Text -> ToolCall
callOf name i = ToolCall (Just i) name (object []) (Just "tool_call")

-- | The input of a run: one human message as an update of the state.
startInput :: Text -> Value
startInput t = object ["messages" .= [messageToValue (human t)]]

-- | Run a compiled graph in a fresh thread, with the Pregel loop, and read its
-- final state.
runIt :: CompiledGraph s u c -> Value -> IO s
runIt cg input = do
  saver <- newGraphSaver
  graphState <$> invokeGraph (defaultRunSettings saver "integration") cg input

-- | A tool that answers @<name>-out@.
echoTool :: Text -> Bool -> Tool
echoTool name direct =
  (mkTool name "echo" (object []) [] (\_ _ -> pure (Right (ToolText (name <> "-out")))))
    { toolReturnDirect = direct
    }

-- | The integration of the state graph, the messages state, the tool node, the
-- routing condition and the agent builder, run by the Pregel loop.
spec :: Spec
spec = describe "LangGraph.Prebuilt integration" $ do
  describe "a graph built from the messages state and the tool node" $ do
    let encode = InputState . schemaEncodeState messagesState
        agentBody (MessagesState ms) = pure $ case reverse ms of
          m : _
            | messageRole m == Tool -> object ["messages" .= [messageToValue (ai "done" [])]]
          _ -> object ["messages" .= [messageToValue (ai "" [callOf "echo" "c1"])]]
        toolsBody st = do
          out <- runToolNode (mkToolNode [echoTool "echo" False]) defaultRuntime (encode st)
          case out of
            OutputMapping _ ms -> pure (object ["messages" .= map messageToValue ms])
            _ -> fail "expected a mapping"
        route st = either (fail . Text.unpack) (pure . (: [])) (toolsCondition "messages" (encode st))
        branch = BranchSpec "tools_condition" route (Just (PathMap [("tools", "tools"), (endNode, endNode)]))
        built = do
          g0 <- addNode "agent" (stateNode agentBody) (newStateGraph messagesState)
          g1 <- addNode "tools" (stateNode toolsBody) g0
          g2 <- setEntryPoint "agent" g1
          g3 <- addConditionalEdges "agent" branch g2
          addEdge "tools" "agent" g3
    it "registers, links and compiles with the reserved channels" $ do
      g <- either (fail . show) pure built
      cg <- either (fail . show) pure (compileGraph [] g)
      map fst (cgNodes cg) `shouldBe` ["agent", "tools"]
      cgStartWrites cg `shouldBe` ["branch:to:agent"]
      map cbChannel (cgBranches cg) `shouldBe` ["branch:agent:tools_condition"]
      (cnWrites <$> lookup "tools" (cgNodes cg)) `shouldBe` Just ["branch:to:agent"]
    it "refuses a duplicate node, an unknown source and a missing entry point" $ do
      g <- either (fail . show) pure built
      errorOf (addNode "agent" (stateNode agentBody) g) `shouldBe` Just (DuplicateNode "agent")
      errorOf (addEdge "ghost" "agent" g) `shouldBe` Just (UnknownNode "ghost")
      let noEntry = addNode "a" (stateNode agentBody) (newStateGraph messagesState) >>= addEdge "a" endNode
      errorOf (noEntry >>= compileGraph []) `shouldBe` Just MissingEntryPoint
    it "loops through the tool node and the routing condition to the end" $ do
      g <- either (fail . show) pure built
      cg <- either (fail . show) pure (compileGraph [] g)
      MessagesState final <- runIt cg (startInput "hi")
      map messageRole final `shouldBe` [Human, Assistant, Tool, Assistant]
      map messageText final `shouldBe` ["hi", "", "echo-out", "done"]
  describe "the agent with a scripted model and one direct tool" $ do
    it "ends the run after the direct tool answers" $ do
      let model = scriptedModel $ \ms -> case reverse ms of
            m : _ | messageRole m == Human -> ai "" [callOf "echo" "c1"]
            _ -> ai "unreachable" []
      cg <- either (fail . show) pure (createReactAgent (agentStateOptions model [echoTool "echo" True]))
      map fst (cgNodes cg) `shouldBe` ["agent", "tools"]
      final <- agentMessages <$> runIt cg (startInput "hi")
      map messageRole final `shouldBe` [Human, Assistant, Tool]
      map messageText final `shouldBe` ["hi", "", "echo-out"]
    it "answers a plain message without tools" $ do
      let model = scriptedModel (\ms -> ai (messageText (last ms)) [])
      cg <- either (fail . show) pure (createReactAgent (agentStateOptions model [echoTool "echo" False]))
      final <- agentMessages <$> runIt cg (startInput "hi?")
      map messageText final `shouldBe` ["hi?", "hi?"]
  where
    errorOf = either Just (const Nothing)
