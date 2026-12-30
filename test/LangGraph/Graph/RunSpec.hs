{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE ScopedTypeVariables #-}
module LangGraph.Graph.RunSpec (spec) where

import Control.Exception (SomeException)
import Data.Aeson (Value (..), object, (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Aeson.Types (parseMaybe, parseJSON)
import Data.IORef (IORef, modifyIORef, newIORef, readIORef)
import Data.List (isInfixOf, nub)
import Data.Maybe (isJust)
import Data.Text (Text)
import LangChain.Core.Messages (messageToValue)
import LangChain.Core.Messages.Modifier (RemoveMessage (..))
import LangGraph.Channels.BinaryOperatorAggregate (BinaryOperatorAggregate, newBinaryOperatorAggregate)
import LangGraph.Channels.Declare (StateSpec, mkField, mkStateSpec)
import LangGraph.Checkpoint.Serde.Base (defaultSerdeConfig, loadsTyped)
import LangGraph.Checkpoint.Serde.JsonPlus ()
import LangGraph.Graph.Message
  ( Message (..)
  , MessagesState (..)
  , messageId
  , messageRole
  , messageText
  , messagesState
  , Role (..)
  )
import LangGraph.Graph.Run
import LangGraph.Graph.Schema
  ( ChannelKind (..)
  , FieldInfo (..)
  , GraphSchema
  , mkGraphSchema
  , withStateCodec
  )
import LangGraph.Graph.State
import LangGraph.Runtime (runtimeFromConfig)
import LangGraph.Store.Base (Store (..))
import LangGraph.Types (Runtime (..), ExecutionInfo (..))
import qualified LangGraph.Types as Types
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy, shouldThrow)

-- | A typed state: the log of the nodes that ran, in order.
newtype St = St {stLog :: [Text]}
  deriving (Eq, Show)

-- | A partial update of the log.
newtype Up = Up {upLog :: Maybe [Types.ChannelUpdate [Text]]}

-- | The log field: an aggregate that appends the lists it receives.
stSpec :: StateSpec St Up
stSpec =
  mkStateSpec
    (St [])
    [ mkField
        "log"
        (newBinaryOperatorAggregate (<>) (Just []) :: BinaryOperatorAggregate [Text])
        (\_ v -> St v)
        []
        upLog
        (loadsTyped defaultSerdeConfig)
    ]

-- | The schema of the log state: its update is an object with a @log@ list.
stSchema :: GraphSchema St Up ()
stSchema =
  withStateCodec
    (\(St l) -> object ["log" .= l])
    ( \v -> case v of
        Object o -> Right (Up ((\l -> [Types.ChannelUpdateValue l]) <$> (KeyMap.lookup "log" o >>= parseMaybe parseJSON)))
        _ -> Left "not an object"
    )
    (mkGraphSchema stSpec [FieldInfo "log" BinaryOperatorKind Nothing])

-- | Unwrap a builder call that must succeed.
ok :: Either StateGraphError a -> a
ok = either (error . show) id

-- | Run a compiled graph in a fresh thread.
runFresh :: CompiledGraph s u c -> Value -> IO s
runFresh cg input = do
  saver <- newGraphSaver
  graphState <$> invokeGraph (defaultRunSettings saver "run-spec") cg input

-- | A node that records that it ran, in an event list, and writes its name to the log.
recording :: IORef [Text] -> Text -> StateNode St
recording events name = stateNode $ \_ -> do
  modifyIORef events (<> [name])
  pure (object ["log" .= [name]])

-- | A node that records the log it saw as it started, and writes its name.
seeing :: IORef [(Text, [Text])] -> Text -> StateNode St
seeing seen name = stateNode $ \(St l) -> do
  modifyIORef seen (<> [(name, l)])
  pure (object ["log" .= [name]])

-- | The tests of the runs of a compiled graph by the Pregel loop.
spec :: Spec
spec = describe "LangGraph.Graph.Run" $ do
  it "runs a chain from the entry point to the end" $ do
    events <- newIORef []
    let g =
          ok $
            addNode "a" (recording events "a") (newStateGraph stSchema)
              >>= addNode "b" (recording events "b")
              >>= setEntryPoint "a"
              >>= addEdge "a" "b"
              >>= setFinishPoint "b"
    cg <- either (fail . show) pure (compileGraph [] g)
    St final <- runFresh cg (object [])
    final `shouldBe` ["a", "b"]
    readIORef events >>= (`shouldBe` ["a", "b"])
  it "a join waits for both sources and runs its target once" $ do
    events <- newIORef []
    let g =
          ok $
            addNode "a" (recording events "a") (newStateGraph stSchema)
              >>= addNode "b" (recording events "b")
              >>= addNode "c" (recording events "c")
              >>= setEntryPoint "a"
              >>= addEdge "a" "b"
              >>= addJoin ["a", "b"] "c"
              >>= setFinishPoint "c"
    cg <- either (fail . show) pure (compileGraph [] g)
    St final <- runFresh cg (object [])
    readIORef events >>= (`shouldBe` ["a", "b", "c"])
    final `shouldBe` ["a", "b", "c"]
  it "a join whose sources run in the same step runs its target once, after both" $ do
    events <- newIORef []
    let g =
          ok $
            addNode "a" (recording events "a") (newStateGraph stSchema)
              >>= addNode "b" (recording events "b")
              >>= addNode "c" (recording events "c")
              >>= setEntryPoint "a"
              >>= setEntryPoint "b"
              >>= addJoin ["a", "b"] "c"
              >>= setFinishPoint "c"
    cg <- either (fail . show) pure (compileGraph [] g)
    St final <- runFresh cg (object [])
    es <- readIORef events
    length (filter (== "c") es) `shouldBe` 1
    last es `shouldBe` "c"
    nub (take 2 es) `shouldSatisfy` \firsts -> length firsts == 2
    length final `shouldBe` 3
  it "a list of route keys schedules several targets in the next step" $ do
    seen <- newIORef []
    let route = BranchSpec "route" (\_ -> pure ["left", "right"]) Nothing
        g =
          ok $
            addNode "router" (seeing seen "router") (newStateGraph stSchema)
              >>= addNode "left" (seeing seen "left")
              >>= addNode "right" (seeing seen "right")
              >>= setEntryPoint "router"
              >>= addConditionalEdges "router" route
              >>= setFinishPoint "left"
              >>= setFinishPoint "right"
    cg <- either (fail . show) pure (compileGraph [] g)
    St final <- runFresh cg (object [])
    es <- readIORef seen
    -- both targets started from the state the router left, so they ran in one superstep
    lookup "left" es `shouldBe` Just ["router"]
    lookup "right" es `shouldBe` Just ["router"]
    final `shouldBe` ["router", "left", "right"]
  it "a path map sends the run to the mapped node" $ do
    events <- newIORef []
    let route = BranchSpec "route" (\_ -> pure ["go"]) (Just (PathMap [("go", "yes"), ("stop", endNode)]))
        g =
          ok $
            addNode "start" (recording events "start") (newStateGraph stSchema)
              >>= addNode "yes" (recording events "yes")
              >>= addNode "no" (recording events "no")
              >>= setEntryPoint "start"
              >>= addConditionalEdges "start" route
              >>= setFinishPoint "yes"
              >>= setFinishPoint "no"
    cg <- either (fail . show) pure (compileGraph [] g)
    _ <- runFresh cg (object [])
    readIORef events >>= (`shouldBe` ["start", "yes"])
  it "a fan-out edge sends one task per item, each with its own argument" $ do
    seen <- newIORef []
    let worker = stateNodeTask $ \task _ -> do
          modifyIORef seen (<> [taskSend task])
          pure (TaskOutput (object ["log" .= (["worker"] :: [Text])]) [])
        fan = FanoutSpec "fan" (\_ -> pure [RouteSend "worker" (String "x"), RouteSend "worker" (String "y")])
        g =
          ok $
            addNode "start" (stateNode (\_ -> pure Null)) (newStateGraph stSchema)
              >>= addNode "worker" worker
              >>= setEntryPoint "start"
              >>= addFanoutEdges "start" fan
              >>= setFinishPoint "worker"
    cg <- either (fail . show) pure (compileGraph [] g)
    St final <- runFresh cg (object [])
    sent <- readIORef seen
    sent `shouldSatisfy` \xs -> Just (String "x") `elem` xs && Just (String "y") `elem` xs && length xs == 2
    final `shouldBe` ["worker", "worker"]
  it "a task body asks for a route with its output" $ do
    events <- newIORef []
    let jump = stateNodeTask $ \_ _ -> pure (TaskOutput Null [RouteTo "target"])
        g =
          ok $
            addNode "jump" jump (newStateGraph stSchema)
              >>= addNode "target" (recording events "target")
              >>= setEntryPoint "jump"
              >>= setFinishPoint "target"
    cg <- either (fail . show) pure (compileGraph [] g)
    _ <- runFresh cg (object [])
    readIORef events >>= (`shouldBe` ["target"])
  it "a node reads the runtime of the run: context, store and execution information" $ do
    seen <- newIORef Nothing
    let stub = Store {storeBatch = \_ -> pure (Right []), storeSupportsTTL = True, storeTTLConfig = Nothing}
        reader = stateNodeTask $ \task _ -> do
          let rt = runtimeFromConfig (taskConfig task)
          modifyIORef seen (const (Just (runtimeContext rt, fmap storeSupportsTTL (runtimeStore rt), executionThreadId <$> runtimeExecutionInfo rt)))
          pure (TaskOutput Null [])
        g =
          ok $
            addNode "reader" reader (newStateGraph stSchema)
              >>= setEntryPoint "reader"
              >>= setFinishPoint "reader"
    cg <- either (fail . show) pure (compileGraph [] g)
    saver <- newGraphSaver
    _ <- invokeGraph ((defaultRunSettings saver "rt") {runContext = Just (String "ctx"), runStore = Just stub}) cg (object [])
    readIORef seen >>= (`shouldBe` Just (Just (String "ctx"), Just True, Just (Just "rt")))
  it "a thread continues from its checkpoint" $ do
    events <- newIORef []
    let g =
          ok $
            addNode "a" (recording events "a") (newStateGraph stSchema)
              >>= setEntryPoint "a"
              >>= setFinishPoint "a"
    cg <- either (fail . show) pure (compileGraph [] g)
    saver <- newGraphSaver
    let settings = defaultRunSettings saver "same-thread"
    _ <- invokeGraph settings cg (object [])
    second <- invokeGraph settings cg (object [])
    graphState second `shouldBe` St ["a", "a"]
    readGraphState settings cg >>= (`shouldBe` St ["a", "a"])
  it "a node that fails stops the run with its error" $ do
    let g =
          ok $
            addNode "boom" (stateNode (\_ -> fail "boom")) (newStateGraph stSchema)
              >>= setEntryPoint "boom"
    cg <- either (fail . show) pure (compileGraph [] g)
    runFresh cg (object []) `shouldThrow` \(e :: SomeException) -> "boom" `isInfixOf` show e
  describe "the messages state" $ do
    let writing update = stateNode (\_ -> pure update)
        build update =
          ok $
            addNode "writer" (writing update) (newStateGraph messagesState)
              >>= setEntryPoint "writer"
              >>= setFinishPoint "writer"
        runMessages update input = do
          cg <- either (fail . show) pure (compileGraph [] (build update))
          runFresh cg input
    it "a node appends a message-like pair to the history" $ do
      MessagesState final <- runMessages (object ["messages" .= [["assistant", "Hello" :: Text]]]) (object [])
      map messageText final `shouldBe` ["Hello"]
      map messageRole final `shouldBe` [Assistant]
    it "a message entering the state receives a non-empty identifier" $ do
      MessagesState first <- runMessages (object ["messages" .= [["assistant", "one" :: Text]]]) (object [])
      MessagesState second <- runMessages (object ["messages" .= [["assistant", "one" :: Text]]]) (object [])
      let ids = map messageId (first ++ second)
      all isJust ids `shouldBe` True
      all (/= Just "") ids `shouldBe` True
      length (nub ids) `shouldBe` 2
    it "an input given as pairs is read like any update" $ do
      let noop = Null
      MessagesState final <- runMessages noop (object ["messages" .= [["user", "Hi" :: Text]]])
      map messageText final `shouldBe` ["Hi"]
      map messageRole final `shouldBe` [Human]
    it "a removal of an unknown identifier fails the run and names it" $ do
      let removal = object ["messages" .= [messageToValue (MessageRemove (RemoveMessage "2"))]]
      cg <- either (fail . show) pure (compileGraph [] (build removal))
      runFresh cg (object ["messages" .= [object ["role" .= ("user" :: Text), "content" .= ("hi" :: Text), "id" .= ("1" :: Text)]]])
        `shouldThrow` \(e :: SomeException) -> "'2'" `isInfixOf` show e
    it "a removal of a known identifier drops the message" $ do
      let removal = object ["messages" .= [messageToValue (MessageRemove (RemoveMessage "1"))]]
      cg <- either (fail . show) pure (compileGraph [] (build removal))
      MessagesState final <-
        runFresh cg (object ["messages" .= [object ["role" .= ("user" :: Text), "content" .= ("hi" :: Text), "id" .= ("1" :: Text)]]])
      final `shouldBe` []
