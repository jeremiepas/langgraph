module LangGraph.Graph.StateSpec (spec) where

import Data.Aeson (Value (Null))
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Channels.Declare (StateSpec, assembleState, mkField, mkStateSpec)
import LangGraph.Channels.LastValue (LastValue, newLastValue)
import LangGraph.Channels.Topic (Topic, newTopic)
import LangGraph.Checkpoint.Serde.Base (defaultSerdeConfig, loadsTyped)
import LangGraph.Checkpoint.Serde.JsonPlus ()
import LangGraph.Graph.Schema (GraphSchema, mkGraphSchema)
import LangGraph.Graph.State
import qualified LangGraph.Types as Types
import LangGraph.Types (Command (..), Goto (..), mkTimeoutPolicy)
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe)

-- | A typed state: a counter and a topic of tags.
data St = St {stCount :: Int, stTags :: [Text]}
  deriving (Eq, Show)

-- | A typed partial update.
data Up = Up {upCount :: Maybe [Types.ChannelUpdate Int], upTags :: Maybe [[Text]]}

-- | The empty update.
noUp :: Up
noUp = Up Nothing Nothing

-- | The channels of the typed state.
stSpec :: StateSpec St Up
stSpec =
  mkStateSpec
    (St 0 [])
    [ mkField "count" (newLastValue "count" :: LastValue Int) (\s v -> s {stCount = v}) 0 upCount
        (loadsTyped defaultSerdeConfig)
    , mkField "tags" (newTopic :: Topic Text) (\s v -> s {stTags = v}) [] upTags
        (loadsTyped defaultSerdeConfig)
    ]

-- | The schema of the typed state.
stSchema :: GraphSchema St Up ()
stSchema = mkGraphSchema stSpec []

-- | Run a wired body, failing the test on an error.
runWiredOk :: WiredBody St Up -> StateSpec St Up -> IO (StateSpec St Up, [Command])
runWiredOk w sp = w sp >>= either (\e -> expectationFailure (show e) >> fail "wired") pure

-- | A schema with no field.
schema :: GraphSchema () () ()
schema = mkGraphSchema (mkStateSpec () []) []

-- | A body that writes nothing.
body :: NodeBody ()
body _ = pure Null

-- | Unwrap a builder call that must succeed.
ok :: Either StateGraphError a -> a
ok = either (error . show) id

-- | The builder with one node named @agent@.
withAgent :: StateGraph () () ()
withAgent = ok (addNode "agent" (stateNode body) (newStateGraph schema))

-- | Drop the result of a builder call.
void' :: Either StateGraphError a -> Either StateGraphError ()
void' = fmap (const ())

-- | The error of a failed call, or a test failure.
failure :: Either StateGraphError a -> IO StateGraphError
failure = either pure (const (expectationFailure "expected an error" >> fail "no error"))

spec :: Spec
spec = describe "LangGraph.Graph.State" $ do
  it "a duplicate node name is refused" $ do
    e <- failure (addNode "agent" (stateNode body) withAgent)
    e `shouldBe` DuplicateNode "agent"
    show e `shouldBe` "Node `agent` already present."
  it "reserved names and characters are refused" $ do
    e1 <- failure (addNode "__start__" (stateNode body) withAgent)
    e1 `shouldBe` ReservedNodeName "__start__"
    e2 <- failure (addNode "a|b" (stateNode body) withAgent)
    e2 `shouldBe` ReservedNodeCharacter "a|b" '|'
    e3 <- failure (addNode "a:b" (stateNode body) withAgent)
    e3 `shouldBe` ReservedNodeCharacter "a:b" ':'
    e4 <- failure (addNode "__end__" (stateNode body) withAgent)
    e4 `shouldBe` ReservedNodeName "__end__"
  it "a deferred node must receive a body before compile" $ do
    let g = ok (addDeferredNode "later" deferredNode withAgent)
    checkNodeBodies g `shouldBe` Left (NodeWithoutBody "later")
    checkNodeBodies (ok (setNode "later" body g)) `shouldBe` Right ()
    e <- failure (setNode "ghost" body g)
    e `shouldBe` UnknownNode "ghost"
  it "node policies win over builder defaults" $ do
    let own = ok' (mkTimeoutPolicy (Just 1) Nothing)
        dflt = ok' (mkTimeoutPolicy (Just 9) Nothing)
        g0 = ok (addNode "own" (stateNode body) {nodeTimeout = Just own} (newStateGraph schema))
        g1 = ok (addNode "plain" (stateNode body) g0)
        g = ok (setNodeDefaults noDefaults {defaultTimeout = Just dflt} g1)
    [(n, nodeTimeout x) | (n, x) <- resolvedNodes g]
      `shouldBe` [("own", Just own), ("plain", Just dflt)]
  it "a join is recorded as one barrier over its sources (the run is in RunSpec)" $ do
    let g0 = ok (addNode "a" (stateNode body) (newStateGraph schema))
        g1 = ok (addNode "b" (stateNode body) g0)
        g2 = ok (addNode "c" (stateNode body) g1)
        g = ok (addJoin ["a", "b"] "c" (ok (addEdge "a" "b" (ok (addEdge "__start__" "a" g2)))))
    graphEdges g `shouldBe` [("__start__", "a"), ("a", "b")]
    graphJoins g `shouldBe` [(["a", "b"], "c")]
  it "an edge from an unknown source is refused immediately" $ do
    e <- failure (addEdge "ghost" "agent" withAgent)
    e `shouldBe` UnknownNode "ghost"
    show e `shouldBe` "Found no node named `ghost`."
    e2 <- failure (addEdge "agent" "ghost" withAgent)
    e2 `shouldBe` UnknownNode "ghost"
  it "edges from __end__ and to __start__ are refused" $ do
    e1 <- failure (addEdge "__end__" "agent" withAgent)
    e1 `shouldBe` EdgeFromEnd
    e2 <- failure (addEdge "agent" "__start__" withAgent)
    e2 `shouldBe` EdgeToStart
    e3 <- failure (addJoin ["agent", "__end__"] "agent" withAgent)
    e3 `shouldBe` EdgeFromEnd
    e4 <- failure (addJoin [] "agent" withAgent)
    e4 `shouldBe` JoinWithoutSource
  it "several plain edges leaving one source are all kept" $ do
    let g0 = ok (addNode "l" (stateNode body) withAgent)
        g1 = ok (addNode "r" (stateNode body) g0)
        g = ok (addEdge "agent" "r" (ok (addEdge "agent" "l" g1)))
    graphEdges g `shouldBe` [("agent", "l"), ("agent", "r")]
    graphJoins g `shouldBe` []
  it "a path map translates route keys" $ do
    let pm = PathMap [("tools", "tools"), ("__end__", "__end__")]
        b = BranchSpec "route" (\_ -> pure ["tools"]) (Just pm)
        g = ok (addConditionalEdges "agent" b withAgent)
    map fst (graphBranches g) `shouldBe` ["agent"]
    runBranch b () >>= (`shouldBe` Right ["tools"])
    runBranch b {branchPathMap = Just (PathMap [])} () >>= (`shouldBe` Left (UnknownRouteKey "tools"))
  it "a list of route keys is translated to its targets in order (the run is in RunSpec)" $ do
    let b = BranchSpec "route" (\_ -> pure ["left", "right"]) Nothing
    runBranch b () >>= (`shouldBe` Right ["left", "right"])
    let pm = PathMap [("l", "left"), ("r", "right")]
    runBranch b {branchRoute = \_ -> pure ["r", "l"], branchPathMap = Just pm} ()
      >>= (`shouldBe` Right ["right", "left"])
  it "duplicate branch names on one source are refused" $ do
    let b = BranchSpec "route" (\_ -> pure []) Nothing
        g = ok (addConditionalEdges "agent" b withAgent)
    e <- failure (addConditionalEdges "agent" b g)
    e `shouldBe` DuplicateBranch "route" "agent"
    show e `shouldBe` "Branch with name `route` already exists for node `agent`."
    e2 <- failure (addConditionalEdges "ghost" b withAgent)
    e2 `shouldBe` UnknownNode "ghost"
  it "an unknown mapped target is refused at compile" $ do
    let b = BranchSpec "pick" (\_ -> pure ["yes"]) (Just (PathMap [("yes", "ghost")]))
        g0 = ok (addNode "router" (stateNode body) (newStateGraph schema))
        g = ok (addConditionalEdges "router" b g0)
    checkBranchTargets g `shouldBe` Left (UnknownBranchTarget "router" "pick" "ghost")
    let okB = b {branchPathMap = Just (PathMap [("yes", "__end__")])}
    checkBranchTargets (ok (addConditionalEdges "router" okB g0)) `shouldBe` Right ()
  it "a sequence links its nodes in order" $ do
    let g = ok (addSequence [(n, stateNode body) | n <- ["a", "b", "c"]] (newStateGraph schema))
    map fst (graphNodes g) `shouldBe` ["a", "b", "c"]
    graphEdges g `shouldBe` [("a", "b"), ("b", "c")]
  it "an empty or repeated sequence is refused" $ do
    e1 <- failure (addSequence [] withAgent)
    e1 `shouldBe` EmptySequence
    show e1 `shouldBe` "Sequence requires at least one node."
    e2 <- failure (addSequence [("x", stateNode body), ("x", stateNode body)] withAgent)
    e2 `shouldBe` DuplicateNode "x"
    e3 <- failure (addSequence [("agent", stateNode body)] withAgent)
    e3 `shouldBe` DuplicateNode "agent"
  it "entry, conditional entry and finish points record their edges" $ do
    let b = BranchSpec "pick" (\_ -> pure ["agent"]) Nothing
        g = ok (setFinishPoint "agent" (ok (setEntryPoint "agent" withAgent)))
    graphEdges g `shouldBe` [("__start__", "agent"), ("agent", "__end__")]
    map (\(s, x) -> (s, branchName x)) (graphBranches (ok (setConditionalEntryPoint b withAgent)))
      `shouldBe` [("__start__", "pick")]
    e <- failure (setEntryPoint "ghost" withAgent)
    e `shouldBe` UnknownNode "ghost"
  it "a graph without an entry point is refused" $ do
    let g = ok (setFinishPoint "agent" withAgent)
    e <- failure (validateGraph [] g)
    e `shouldBe` MissingEntryPoint
    show e `shouldBe` "Graph must have an entry point: add an edge from `__start__`."
    validateGraph [] (ok (setEntryPoint "agent" g)) `shouldBe` Right ()
  it "a conditional edge from start is an entry point" $ do
    let b = BranchSpec "pick" (\_ -> pure ["agent"]) Nothing
    validateGraph [] (ok (setConditionalEntryPoint b withAgent)) `shouldBe` Right ()
  it "validation names an unknown interrupt, branch target and bodyless node" $ do
    let g = ok (setEntryPoint "agent" withAgent)
    validateGraph ["ghost"] g `shouldBe` Left (UnknownInterruptNode "ghost")
    show (UnknownInterruptNode "ghost") `shouldBe` "Interrupt node `ghost` not found."
    validateGraph ["agent"] g `shouldBe` Right ()
    let b = BranchSpec "pick" (\_ -> pure ["yes"]) (Just (PathMap [("yes", "ghost")]))
    validateGraph [] (ok (addConditionalEdges "agent" b g))
      `shouldBe` Left (UnknownBranchTarget "agent" "pick" "ghost")
    validateGraph [] (ok (addDeferredNode "later" deferredNode g))
      `shouldBe` Left (NodeWithoutBody "later")
  it "a compiled graph carries the reserved channels" $ do
    let b = BranchSpec "route" (\_ -> pure ["a"]) (Just (PathMap [("a", "a"), ("e", "__end__")]))
        g0 = ok (addNode "a" (stateNode body) withAgent)
        g1 = ok (addNode "b" (stateNode body) g0)
        g2 = ok (addNode "c" (stateNode body) g1)
        g3 = ok (addConditionalEdges "agent" b g2)
        g = ok (addJoin ["a", "b"] "c" (ok (addEdge "a" "b" (ok (setEntryPoint "a" g3)))))
    case compileGraph [] g of
      Left e -> expectationFailure (show e)
      Right cg -> do
        cgStartChannel cg `shouldBe` "__start__"
        cgStartWrites cg `shouldBe` ["branch:to:a"]
        map cbChannel (cgBranches cg) `shouldBe` ["branch:agent:route"]
        map cbTargets (cgBranches cg) `shouldBe` [Just ["branch:to:a"]]
        cgBarriers cg `shouldBe` [("join:a+b:c", ["a", "b"])]
        let node n = maybe (error "no node") id (lookup n (cgNodes cg))
        cnTriggers (node "a") `shouldBe` ["branch:to:a"]
        cnWrites (node "a") `shouldBe` ["branch:to:b", "join:a+b:c"]
        cnTriggers (node "c") `shouldBe` ["branch:to:c", "join:a+b:c"]
        cnInput (node "a") `shouldBe` NodeInput []
  it "compile refuses an invalid builder" $ do
    e <- failure (either Left (const (Right ())) (compileGraph [] withAgent))
    e `shouldBe` MissingEntryPoint
  it "a node that leaves a policy unset receives the builder default" $ do
    let own = ok' (mkTimeoutPolicy (Just 1) Nothing)
        dflt = ok' (mkTimeoutPolicy (Just 9) Nothing)
        g0 = ok (addNode "own" (stateNode body) {nodeTimeout = Just own} (newStateGraph schema))
        g1 = ok (addNode "plain" (stateNode body) g0)
        g = ok (setNodeDefaults noDefaults {defaultTimeout = Just dflt} (ok (setEntryPoint "own" g1)))
    case compileGraph [] g of
      Left e -> expectationFailure (show e)
      Right cg ->
        [(n, nodeTimeout (cnNode x)) | (n, x) <- cgNodes cg]
          `shouldBe` [("own", Just own), ("plain", Just dflt)]
  it "a compiled builder refuses every later change and the graph is unchanged" $ do
    let g = ok (setEntryPoint "agent" withAgent)
    (cg, done) <- either (\e -> expectationFailure (show e) >> fail "compile") pure (compileBuilder [] g)
    isCompiled done `shouldBe` True
    mapM_
      (\r -> failure r >>= (`shouldBe` AlreadyCompiled))
      [ void' (addNode "late" (stateNode body) done)
      , void' (addEdge "agent" "__end__" done)
      , void' (addJoin ["agent"] "__end__" done)
      , void' (setEntryPoint "agent" done)
      , void' (setFinishPoint "agent" done)
      , void' (addSequence [("s", stateNode body)] done)
      , void' (setNode "agent" body done)
      , void' (setNodeDefaults noDefaults done)
      , void' (addConditionalEdges "agent" (BranchSpec "r" (\_ -> pure []) Nothing) done)
      ]
    map fst (cgNodes cg) `shouldBe` ["agent"]
    map fst (graphNodes done) `shouldBe` ["agent"]
    case compileGraph [] done of
      Left e -> expectationFailure (show e)
      Right cg2 -> map fst (cgNodes cg2) `shouldBe` ["agent"]
  it "a two-node typed graph increments a counter then appends to a topic" $ do
    let inc = wireBody stSchema $ \st ->
          pure (NodeUpdate noUp {upCount = Just [Types.ChannelUpdateValue (stCount st + 1)]})
        app = wireBody stSchema $ \st ->
          pure (NodeUpdate noUp {upTags = Just [["seen " <> Text.pack (show (stCount st))]]})
    (s1, c1) <- runWiredOk inc stSpec
    (s2, c2) <- runWiredOk app s1
    assembleState s2 `shouldBe` St 1 ["seen 1"]
    (c1, c2) `shouldBe` ([], [])
  it "a node command and nested results pass through adaptNodeResult" $ do
    let cmd = Command Nothing Nothing Nothing (GotoNodes ["b"])
        r = NodeResults [NodeUpdate noUp, NodeCommand cmd, NodeResults [NodeCommand cmd]]
    fmap (\(us, cs) -> (length us, cs)) (adaptNodeResult stSchema r) `shouldBe` Right (1, [cmd, cmd])
    (s, cs) <- runWiredOk (wireBody stSchema (\_ -> pure r)) stSpec
    assembleState s `shouldBe` St 0 []
    cs `shouldBe` [cmd, cmd]
  it "a JSON node body returning null writes nothing and a missing body has no wiring" $ do
    let node = stateNode (\_ -> pure Null) :: StateNode St
    case wireStateNode stSchema node of
      Nothing -> expectationFailure "expected a wiring"
      Just w -> do
        (s, cs) <- runWiredOk w stSpec
        (assembleState s, cs) `shouldBe` (St 0 [], [])
    case wireStateNode stSchema (deferredNode :: StateNode St) of
      Nothing -> pure ()
      Just _ -> expectationFailure "expected no wiring"
  where
    ok' =either (error . show) id
