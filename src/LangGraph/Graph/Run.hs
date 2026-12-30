-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
{-# LANGUAGE TypeFamilies #-}

-- | Run a compiled state graph with the Pregel loop.
--
-- 'toPregel' turns a 'CompiledGraph' into a 'Pregel' graph. The whole state
-- lives in one channel, @__state__@, that applies the partial updates of the
-- nodes to the typed channels of the schema, so reducers such as add-messages
-- keep working. The entry edges are written by a @__start__@ task that applies
-- the input; every other node is triggered by its @branch:to:\<node\>@ channel
-- and by the barrier channel of each join that targets it. A node reads the
-- state as the step started, returns an update, and the task writes that
-- update, the trigger channels of its plain edges, the barrier channels of its
-- joins and the routes of its conditional edges, which see the state after the
-- update. Several nodes triggered in one step run in the same superstep and
-- read the same state.
--
-- Each task runs its body with a run configuration that carries the runtime of
-- the run (context, store and execution information), so a body reads it with
-- 'LangGraph.Runtime.runtimeFromConfig'.
module LangGraph.Graph.Run
  ( RunSettings (..)
  -- ^ The checkpointer, thread, context, store and limits of one run.
  , GraphResult (..)
  -- ^ The final state of a run and the interrupts of a run that paused.
  , defaultRunSettings
  -- ^ Settings for a thread, with no context, no store and no breakpoint.
  , newGraphSaver
  -- ^ A fresh in-memory checkpointer that accepts the channel values of a graph.
  , stateChannelName
  -- ^ The name of the channel that holds the state.
  , toPregel
  -- ^ Turn a compiled graph into a Pregel graph.
  , invokeGraph
  -- ^ Run a compiled graph on a JSON input and read the final state.
  , readGraphState
  -- ^ Read the state of a thread from its latest checkpoint.
  ) where

import Control.Exception (throwIO)
import Control.Monad (foldM)
import Data.Aeson (Value (..), (.:), (.=))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.Aeson.Types as Aeson
import qualified Data.ByteString as ByteString
import Data.List (nub)
import qualified Data.Map as Map
import Data.Maybe (fromMaybe)
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Channels.Base (Channel (..))
import LangGraph.Channels.Checkpoint (ChannelRestoreSpec (..), SomeChannel (..))
import LangGraph.Channels.Declare (StateSpec, assembleState, checkpointMap, restoreChans, stepChannels)
import LangGraph.Channels.EphemeralValue (EphemeralValue, newEphemeralValueNoGuard)
import LangGraph.Checkpoint.Base
  ( CheckpointConfig
  , CheckpointSaver
  , ThreadId (..)
  , checkpointSerdeConfig
  , rootConfig
  , withAllowlist
  )
import LangGraph.Checkpoint.Memory (memoryCheckpointSaver, newMemorySaver)
import LangGraph.Checkpoint.Serde.Base
  ( TypeTag (..)
  , TypedValue (..)
  , defaultSerdeConfig
  , dumpsTyped
  , loadsTyped
  , serdeTags
  , withAllowedTags
  )
import LangGraph.Checkpoint.Serde.JsonPlus ()
import LangGraph.Checkpoint.Serde.Types ()
import LangGraph.Errors (LangGraphError (EmptyChannel))
import qualified LangGraph.Errors as Errors
import LangGraph.Graph.Schema
  ( GraphSchema
  , schemaDecodeUpdate
  , schemaPrepareUpdate
  , schemaSetRemaining
  , schemaStateSpec
  )
import LangGraph.Graph.State
  ( CompiledBranch (..)
  , CompiledGraph (..)
  , CompiledNode (..)
  , FanoutSpec (..)
  , Route (..)
  , StateNode (..)
  , TaskContext (..)
  , TaskOutput (..)
  , branchToChannel
  , endNode
  , runBranch
  , startChannel
  , startNode
  )
import LangGraph.Pregel.Algo (BreakpointSelector (NamedNodes))
import LangGraph.Pregel.Constants (tasksChannel)
import LangGraph.Pregel.Graph
  ( GraphNode (MkGraphNode)
  , InvokeOptions (..)
  , InvokeResult (..)
  , NodeContext (..)
  , Pregel (..)
  , defaultInvokeOptions
  , defaultWriters
  , getState
  , invoke
  )
import LangGraph.Pregel.IO (ChannelSelector (SelectOne))
import LangGraph.Pregel.Loop (LoopInput (..))
import LangGraph.Pregel.Write (sendValue)
import LangGraph.Runtime (configWithRuntime, defaultRuntime)
import LangGraph.Store.Base (Store)
import LangGraph.Types
  ( ExecutionInfo (..)
  , Interrupt
  , Runtime (..)
  , Send (..)
  , StateSnapshot (..)
  )
import qualified LangGraph.Types as Types
import LangGraph.Types.Config (defaultRunConfig)

-- | The settings of one run: where it is saved, which thread it belongs to and
--   what its tasks see in their runtime.
data RunSettings = RunSettings
  { -- | The checkpointer of the run.
    runSaver :: CheckpointSaver Aeson.Value
  , -- | The thread the run belongs to.
    runThread :: Text
  , -- | The context value the runtime of every task carries, if any.
    runContext :: Maybe Aeson.Value
  , -- | The store the runtime of every task carries, if any.
    runStore :: Maybe Store
  , -- | The recursion limit of the run.
    runRecursionLimit :: Int
  , -- | The nodes to pause before.
    runInterruptBefore :: [Text]
  , -- | The nodes to pause after.
    runInterruptAfter :: [Text]
  }

-- | The final state of a run and the interrupts of a run that paused.
data GraphResult s = GraphResult
  { -- | The state when the run stopped.
    graphState :: s
  , -- | The interrupts of a run that paused; empty when it ran to the end.
    graphInterrupts :: [Interrupt]
  }

-- | Settings for a thread with a saver: no context, no store, a recursion
--   limit of 25 and no breakpoint.
defaultRunSettings :: CheckpointSaver Aeson.Value -> Text -> RunSettings
defaultRunSettings saver thread = RunSettings saver thread Nothing Nothing 25 [] []

-- | A fresh in-memory checkpointer that accepts the JSON channel values a
--   compiled graph stores.
newGraphSaver :: IO (CheckpointSaver Aeson.Value)
newGraphSaver =
  withAllowlist (serdeTags (Proxy :: Proxy Aeson.Value)) . memoryCheckpointSaver
    <$> newMemorySaver checkpointSerdeConfig

-- | The name of the channel that holds the state.
stateChannelName :: Text
stateChannelName = "__state__"

-- | The name of the channel that counts the steps taken, which gives the
--   remaining-step counter of the state.
stepsChannelName :: Text
stepsChannelName = "__steps__"

-- | The channel of the state: it applies the partial updates of one step to the
--   typed channels of the schema, and is stored as the JSON form of their
--   checkpoint map.
newtype StateChannel s u = StateChannel (StateSpec s u)

-- | The JSON form of a serialized channel value.
typedToJson :: TypedValue -> Aeson.Value
typedToJson (TypedValue (TypeTag tag) payload) =
  Aeson.object ["tag" .= tag, "payload" .= (map fromIntegral (ByteString.unpack payload) :: [Int])]

-- | Read a serialized channel value back from its JSON form.
typedFromJson :: Aeson.Value -> Maybe TypedValue
typedFromJson =
  Aeson.parseMaybe $ Aeson.withObject "typed value" $ \o -> do
    tag <- o .: "tag"
    payload <- o .: "payload"
    pure (TypedValue (TypeTag tag) (ByteString.pack (map fromIntegral (payload :: [Int]))))

-- | Restore the channels of a state spec from the stored JSON form.
restoreSpec :: StateSpec s u -> Aeson.Value -> Either LangGraphError (StateSpec s u)
restoreSpec spec (Object o) = do
  pairs <- traverse one (KeyMap.toList o)
  restoreChans spec (Map.fromList pairs)
  where
    one (k, v) = maybe (Left EmptyChannel) (\t -> Right (Key.toText k, t)) (typedFromJson v)
restoreSpec spec Null = Right spec
restoreSpec _ _ = Left EmptyChannel

instance Channel (StateChannel s u) where
  type ChannelValue (StateChannel s u) = s
  type ChannelUpdate (StateChannel s u) = u
  type ChannelStored (StateChannel s u) = Aeson.Value

  channelUpdate (StateChannel spec) updates = do
    spec' <- foldM (\sp u -> fst <$> stepChannels sp u) spec updates
    pure (StateChannel spec', not (null updates))
  channelRead (StateChannel spec) = Right (assembleState spec)
  channelStored (StateChannel spec) = Just (Aeson.toJSON (Map.map typedToJson (checkpointMap spec)))
  channelRestore ch@(StateChannel spec) stored = case stored of
    Nothing -> ch
    Just v -> either (const ch) StateChannel (restoreSpec spec v)

-- | The channel of a join: it is available once every source has written its
--   name, and it resets when its target consumes it.
data JoinChannel = JoinChannel [Text] [Text]

instance Channel JoinChannel where
  type ChannelValue JoinChannel = ()
  type ChannelUpdate JoinChannel = Types.ChannelUpdate Text
  type ChannelStored JoinChannel = Aeson.Value

  channelUpdate (JoinChannel names seen) updates =
    let written = [n | u <- updates, let n = updateText u, n `elem` names]
        seen' = nub (seen ++ written)
     in Right (JoinChannel names seen', seen' /= seen)
    where
      updateText (Types.ChannelUpdateValue t) = t
      updateText (Types.ChannelUpdateOverwrite t) = t
  channelRead (JoinChannel names seen) =
    if all (`elem` seen) names then Right () else Left EmptyChannel
  channelStored (JoinChannel _ seen) = if null seen then Nothing else Just (Aeson.toJSON seen)
  channelRestore (JoinChannel names _) stored =
    JoinChannel names (fromMaybe [] (stored >>= Aeson.parseMaybe Aeson.parseJSON))
  channelConsume ch@(JoinChannel names seen)
    | all (`elem` seen) names = Right (JoinChannel names [], True)
    | otherwise = Right (ch, False)

-- | A channel that holds the last value of a step, such as a trigger channel.
ephemeralChannel :: Text -> SomeChannel Aeson.Value
ephemeralChannel name =
  SomeChannel
    ChannelRestoreSpec
      { restoreName = name
      , restoreChannel = newEphemeralValueNoGuard name :: EphemeralValue Aeson.Value
      , restoreNeedsHistory = False
      , restoreDecodeStored = Right
      , restoreDecodeWrite = Right . Types.ChannelUpdateValue
      }

-- | The channel of a join over its sources.
joinSome :: Text -> [Text] -> SomeChannel Aeson.Value
joinSome name sources =
  SomeChannel
    ChannelRestoreSpec
      { restoreName = name
      , restoreChannel = JoinChannel sources []
      , restoreNeedsHistory = False
      , restoreDecodeStored = Right
      , restoreDecodeWrite = \v -> case v of
          String t -> Right (Types.ChannelUpdateValue t)
          _ -> Left EmptyChannel
      }

-- | The channel of the state of a schema.
stateSome :: GraphSchema s u c -> SomeChannel Aeson.Value
stateSome schema =
  SomeChannel
    ChannelRestoreSpec
      { restoreName = stateChannelName
      , restoreChannel = StateChannel (schemaStateSpec schema)
      , restoreNeedsHistory = False
      , restoreDecodeStored = Right
      , restoreDecodeWrite = either (Left . Errors.GraphError) Right . schemaDecodeUpdate schema
      }

-- | The stored form of any channel of a compiled graph, which is JSON.
encodeChannel :: SomeChannel Aeson.Value -> Maybe Aeson.Value
encodeChannel (SomeChannel sp) = do
  stored <- channelStored (restoreChannel sp)
  either (const Nothing) Just (loadsTyped valueConfig (dumpsTyped stored))
  where
    -- the JSON value tag is not in the default allowlist
    valueConfig = withAllowedTags (serdeTags (Proxy :: Proxy Aeson.Value)) defaultSerdeConfig

-- | Raise a graph error from a task.
refuse :: Text -> IO a
refuse = throwIO . Errors.GraphError . Types.InvalidUpdateError

-- | The runtime a task of the node carries.
runtimeOf :: RunSettings -> Text -> Runtime
runtimeOf settings name =
  defaultRuntime
    { runtimeContext = runContext settings
    , runtimeStore = runStore settings
    , runtimeExecutionInfo =
        Just
          ExecutionInfo
            { executionCheckpointId = Nothing
            , executionCheckpointNs = ""
            , executionTaskId = name
            , executionThreadId = Just (runThread settings)
            , executionRunId = Nothing
            , executionNodeAttempt = 1
            , executionNodeFirstAttemptTime = Nothing
            }
    }

-- | The writes of a route: the trigger channel of a node, or a @Send@ packet.
routeWrites :: [Text] -> Text -> Route -> IO [(Text, Aeson.Value)]
routeWrites known source route = case route of
  RouteTo target
    | target == endNode -> pure []
    | target `elem` known -> pure [(branchToChannel target, String source)]
    | otherwise -> refuse ("Node `" <> target <> "` is not a node of the graph, it cannot be routed to.")
  RouteSend target arg
    | target `elem` known -> pure [(tasksChannel, sendValue (Send target arg Nothing))]
    | otherwise -> refuse ("Node `" <> target <> "` is not a node of the graph, it cannot be sent to.")

-- | Run the body of one task: read the state, run the body, write its update
--   and the routes of its edges. The conditional edges of the node see the state
--   with the update applied.
runTask ::
  RunSettings ->
  CompiledGraph s u c ->
  Text ->
  [Text] ->
  (TaskContext -> s -> IO TaskOutput) ->
  NodeContext ->
  IO [(Text, Aeson.Value)]
runTask settings cg name edgeWrites body ctx = do
  let schema = cgSchema cg
      spec0 = schemaStateSpec schema
      known = map fst (cgNodes cg)
  spec <- either throwIO pure (maybe (Right spec0) (restoreSpec spec0) (nodeRead ctx stateChannelName))
  let -- the start task opens an invocation, so it counts from zero whatever
      -- the checkpoint of an earlier invocation stored
      steps
        | name == startNode = 0
        | otherwise = fromMaybe 0 (nodeRead ctx stepsChannelName >>= Aeson.parseMaybe Aeson.parseJSON) :: Int
      -- the loop refuses a step past the limit, and the step of this task is
      -- @steps@, so the steps that still may follow it are one fewer
      withSteps = schemaSetRemaining schema (runRecursionLimit settings - steps - 1)
      st = withSteps (assembleState spec)
      runConfig = configWithRuntime (runtimeOf settings name) defaultRunConfig
  out <- body (TaskContext runConfig (nodeSend ctx)) st
  (stateWrites, st') <- case outUpdate out of
    Null -> pure ([], st)
    v -> do
      prepared <- schemaPrepareUpdate schema st v >>= either (throwIO . Errors.GraphError) pure
      u <- either (throwIO . Errors.GraphError) pure (schemaDecodeUpdate schema prepared)
      (spec', _) <- either throwIO pure (stepChannels spec u)
      pure ([(stateChannelName, prepared)], withSteps (assembleState spec'))
  branchRoutes <-
    fmap concat . traverse (\cb -> either (refuseBranch name) (pure . map RouteTo) =<< runBranch (cbSpec cb) st') $
      [cb | cb <- cgBranches cg, cbSource cb == name]
  fanRoutes <- fmap concat . traverse (\(_, f) -> fanoutRoute f st') $ [x | x@(s, _) <- cgFanouts cg, s == name]
  routed <- concat <$> traverse (routeWrites known name) (branchRoutes ++ fanRoutes ++ outRoutes out)
  pure
    ( stateWrites
        ++ [(stepsChannelName, Aeson.toJSON (steps + 1))]
        ++ [(c, String name) | c <- edgeWrites]
        ++ routed
    )
  where
    refuseBranch source e = refuse ("At '" <> source <> "' node: " <> Text.pack (show e))

-- | Turn a compiled graph into a Pregel graph. The @__start__@ task applies the
--   input to the state and takes the entry edges; every node is a task wired
--   to its trigger channels; the output is the state channel.
toPregel :: RunSettings -> CompiledGraph s u c -> Pregel
toPregel settings cg =
  Pregel
    { pregelNodes = startTask : map userTask (cgNodes cg)
    , pregelChannels =
        [ephemeralChannel startChannel, ephemeralChannel stepsChannelName, stateSome (cgSchema cg)]
          ++ [ephemeralChannel (branchToChannel n) | (n, _) <- cgNodes cg]
          ++ [joinSome c sources | (c, sources) <- cgBarriers cg]
    , pregelInput = SelectOne startChannel
    , pregelOutput = SelectOne stateChannelName
    , pregelSaver = runSaver settings
    , pregelEncode = encodeChannel
    , pregelInterruptBefore = selector (runInterruptBefore settings)
    , pregelInterruptAfter = selector (runInterruptAfter settings)
    , pregelWriters = defaultWriters
    }
  where
    selector [] = Nothing
    selector names = Just (NamedNodes names)
    startTask =
      node startNode [startChannel] $ \ctx ->
        runTask settings cg startNode (cgStartWrites cg) (\_ _ -> pure (TaskOutput (fromMaybe Null (nodeRead ctx startChannel)) [])) ctx
    userTask (name, cn) =
      node name (cnTriggers cn) $
        runTask settings cg name (cnWrites cn) (bodyOf name (cnNode cn))
    node name triggers body = MkGraphNode name triggers body [] [] Nothing
    bodyOf name spec = case (nodeTaskBody spec, nodeBody spec) of
      (Just body, _) -> body
      (Nothing, Just body) -> \_ s -> (\v -> TaskOutput v []) <$> body s
      (Nothing, Nothing) -> \_ _ -> refuse ("Node `" <> name <> "` has no body.")

-- | The state held by a saved checkpoint value of a graph.
stateOfValue :: CompiledGraph s u c -> Aeson.Value -> Either LangGraphError s
stateOfValue cg v = assembleState <$> restoreSpec (schemaStateSpec (cgSchema cg)) v

-- | Run a compiled graph on a JSON input and read the final state. The input
--   is an update of the state, read with the schema's codec, as the first task
--   writes it; a thread that already has a checkpoint continues from its state.
invokeGraph :: RunSettings -> CompiledGraph s u c -> Aeson.Value -> IO (GraphResult s)
invokeGraph settings cg input = do
  let options = (defaultInvokeOptions (config settings)) {invokeRecursionLimit = runRecursionLimit settings}
  result <- invoke (toPregel settings cg) options (InputValue input)
  st <- either throwIO pure (stateOfValue cg (invokeValue result))
  pure (GraphResult st (invokeInterrupts result))

-- | Read the state of a thread from its latest checkpoint.
readGraphState :: RunSettings -> CompiledGraph s u c -> IO s
readGraphState settings cg = do
  snapshot <- getState (toPregel settings cg) (config settings)
  either throwIO pure (stateOfValue cg (stateSnapshotValues snapshot))

-- | The checkpoint configuration of the thread of the settings.
config :: RunSettings -> CheckpointConfig
config = rootConfig . ThreadId . runThread
