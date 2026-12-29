{-# LANGUAGE OverloadedStrings #-}
module LangGraph.PrebuiltIntegrationSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Foldable (toList)
import Data.List (nub)
import Data.Text (Text)
import qualified Data.Text as Text
import LangChain.Core.Messages (messageFromValue, messageToValue)
import LangChain.Core.Messages.AI (newAIMessage)
import LangChain.Core.Messages.Base (Content (..), emptyBaseMessage)
import LangChain.Core.Messages.Human (HumanMessage (..))
import LangGraph.Channels.Declare (StateSpec, assembleState, stepChannels)
import LangGraph.Graph.Message
  ( Message (..)
  , MessagesState (..)
  , MessagesUpdate (..)
  , Role (..)
  , ToolCall (..)
  , messageRole
  , messageText
  , messagesState
  )
import LangGraph.Graph.Schema
  ( GraphSchema
  , ManagedValueSpec (..)
  , schemaEncodeState
  , schemaStateSpec
  , withManaged
  , withStateCodec
  )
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
  , runBranch
  , setEntryPoint
  , stateNode
  , wireStateNode
  )
import LangGraph.Prebuilt
  ( ToolNodeInput (..)
  , ToolNodeOutput (..)
  , ToolResult (..)
  , Tool (toolReturnDirect)
  , agentOptions
  , createReactAgent
  , mkTool
  , mkToolNode
  , runToolNode
  , scriptedModel
  , toolsCondition
  )
import LangGraph.Runtime (defaultRuntime)
import LangGraph.Types (ChannelUpdate (..))
import Test.Hspec (Spec, describe, it, shouldBe)

human :: Text -> Message
human t = MessageHuman (HumanMessage (emptyBaseMessage (TextContent t)))

ai :: Text -> [ToolCall] -> Message
ai t calls = MessageAI (newAIMessage (emptyBaseMessage (TextContent t)) calls [] Nothing)

callOf :: Text -> Text -> ToolCall
callOf name i = ToolCall (Just i) name (object []) (Just "tool_call")

-- | The messages state declared with a remaining-steps managed field and a codec.
schema :: GraphSchema MessagesState MessagesUpdate ()
schema =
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

-- | The state after a human message was written.
startState :: Text -> IO (StateSpec MessagesState MessagesUpdate)
startState t =
  either (fail . show) (pure . fst) $
    stepChannels (schemaStateSpec schema) (MessagesUpdate (Just [ChannelUpdateValue [human t]]))

-- | Run a compiled graph from its start writes to the end, one node at a time:
-- a node's successors are its plain edges and the targets of its branches.
drive :: CompiledGraph MessagesState MessagesUpdate () -> StateSpec MessagesState MessagesUpdate -> IO [Message]
drive cg = go (30 :: Int) (names (cgStartWrites cg))
  where
    names = map (Text.drop (Text.length "branch:to:"))
    go _ [] sp = let MessagesState ms = assembleState sp in pure ms
    go 0 _ _ = fail "the graph did not stop"
    go n frontier sp = do
      (sp', next) <- runAll frontier sp
      go (n - 1) (filter (/= endNode) (nub next)) sp'
    runAll [] sp = pure (sp, [])
    runAll (x : xs) sp = do
      node <- maybe (fail ("no node " <> Text.unpack x)) pure (lookup x (cgNodes cg))
      wired <- maybe (fail "no body") pure (wireStateNode schema (cnNode node))
      sp' <- wired sp >>= either (fail . show) (pure . fst)
      routed <- fmap concat . mapM (\b -> runBranch (cbSpec b) (assembleState sp') >>= either (fail . show) pure) $
        [b | b <- cgBranches cg, cbSource b == x]
      (sp'', rest) <- runAll xs sp'
      pure (sp'', names (cnWrites node) ++ routed ++ rest)

-- | A tool that answers @<name>-out@.
echoTool :: Text -> Bool -> Tool
echoTool name direct =
  (mkTool name "echo" (object []) [] (\_ _ -> pure (Right (ToolText (name <> "-out")))))
    { toolReturnDirect = direct
    }

-- | The integration of the state graph, the messages state, the tool node, the
-- routing condition and the agent builder.
spec :: Spec
spec = describe "LangGraph.Prebuilt integration" $ do
  describe "a graph built from the declared schema and the tool node" $ do
    let encode = InputState . schemaEncodeState schema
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
          g0 <- addNode "agent" (stateNode agentBody) (newStateGraph schema)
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
      let noEntry = addNode "a" (stateNode agentBody) (newStateGraph schema) >>= addEdge "a" endNode
      errorOf (noEntry >>= compileGraph []) `shouldBe` Just MissingEntryPoint
    it "loops through the tool node and the routing condition to the end" $ do
      g <- either (fail . show) pure built
      cg <- either (fail . show) pure (compileGraph [] g)
      start <- startState "hi"
      final <- drive cg start
      map messageRole final `shouldBe` [Human, Assistant, Tool, Assistant]
      map messageText final `shouldBe` ["hi", "", "echo-out", "done"]
  describe "the agent with a scripted model and one direct tool" $ do
    it "ends the run after the direct tool answers" $ do
      let model = scriptedModel $ \ms -> case reverse ms of
            m : _ | messageRole m == Human -> ai "" [callOf "echo" "c1"]
            _ -> ai "unreachable" []
          opts = agentOptions model [echoTool "echo" True] schema (\(MessagesState ms) -> ms)
      cg <- either (fail . show) pure (createReactAgent opts)
      map fst (cgNodes cg) `shouldBe` ["agent", "tools"]
      start <- startState "hi"
      final <- drive cg start
      map messageRole final `shouldBe` [Human, Assistant, Tool]
      map messageText final `shouldBe` ["hi", "", "echo-out"]
    it "answers a plain message without tools" $ do
      let model = scriptedModel (\ms -> ai (messageText (last ms)) [])
          opts = agentOptions model [echoTool "echo" False] schema (\(MessagesState ms) -> ms)
      cg <- either (fail . show) pure (createReactAgent opts)
      start <- startState "hi?"
      final <- drive cg start
      map messageText final `shouldBe` ["hi?", "hi?"]
  where
    errorOf = either Just (const Nothing)
