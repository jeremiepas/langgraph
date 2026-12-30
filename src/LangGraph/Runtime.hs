-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The runtime value a node receives.
--
-- It carries the context, the store, the stream writer, the heartbeat, the
-- previous return value, the execution information and the run control. The
-- default runtime has no context, store, previous value or execution
-- information, and its writer and heartbeat do nothing. Merging takes the
-- other runtime's fields when present and never erases a field with an
-- absent one; overriding replaces the named fields exactly.
--
-- "LangGraph.Graph.Run" places the runtime of a run in the configuration of
-- every task, with the context and store of the run and the execution
-- information of the task, so a node body reads it with 'runtimeFromConfig'.
module LangGraph.Runtime
  ( Runtime (..)
  , ExecutionInfo (..)
  , RunControl (..)
  , defaultRuntime
  , runtimeFromConfig
  , configWithRuntime
  , mergeRuntime
  , RuntimeOverrides (..)
  , noOverrides
  , overrideRuntime
  , patchExecutionInfo
  , runtimeDrainReason
  , runtimeDrainRequested
  ) where

import Data.Maybe (fromMaybe, isJust)
import Data.IORef (readIORef)
import Data.Text (Text)
import Data.Aeson (Value)
import LangGraph.Types
  ( ExecutionInfo (..)
  , GraphError (..)
  , RunConfig (..)
  , RunControl (..)
  , Runtime (..)
  )
import LangGraph.Store.Base (Store)

-- | The default runtime: no context, store, previous value, execution
-- information or control, with a stream writer and a heartbeat that do nothing.
defaultRuntime :: Runtime
defaultRuntime = Runtime
  { runtimeContext = Nothing
  , runtimeStore = Nothing
  , runtimeStreamWriter = \_ -> pure ()
  , runtimeHeartbeat = pure ()
  , runtimePrevious = Nothing
  , runtimeExecutionInfo = Nothing
  , runtimeControl = Nothing
  }

-- | The runtime of a run configuration: the runtime the configuration already
-- carries, or else the default runtime fed with the store and the stream writer
-- of the configuration.
runtimeFromConfig :: RunConfig -> Runtime
runtimeFromConfig config = fromMaybe fromParts (configRuntime config)
  where
    fromParts = defaultRuntime
      { runtimeStore = configStore config
      , runtimeStreamWriter = configStreamWriter config
      }

-- | Place a run-scoped runtime in a configuration so that a node body reading
-- 'runtimeFromConfig' sees it. The runtime is merged over the one the
-- configuration already carries (or over the one built from its store and
-- writer), so the run-scoped fields win and absent ones erase nothing.
-- 'LangGraph.Graph.Run.invokeGraph' calls this before every node body runs.
configWithRuntime :: Runtime -> RunConfig -> RunConfig
configWithRuntime runtime config =
  config { configRuntime = Just (mergeRuntime (runtimeFromConfig config) runtime) }

-- | Merge two runtimes: the second one's fields win when it provides them, and
-- an absent context, store, previous value, execution information or control
-- never erases the first one's value. The writer and heartbeat are always
-- provided, so the second one's are taken.
mergeRuntime :: Runtime -> Runtime -> Runtime
mergeRuntime current other = Runtime
  { runtimeContext = pick runtimeContext
  , runtimeStore = pick runtimeStore
  , runtimeStreamWriter = runtimeStreamWriter other
  , runtimeHeartbeat = runtimeHeartbeat other
  , runtimePrevious = pick runtimePrevious
  , runtimeExecutionInfo = pick runtimeExecutionInfo
  , runtimeControl = pick runtimeControl
  }
  where
    pick :: (Runtime -> Maybe a) -> Maybe a
    pick field = maybe (field current) Just (field other)

-- | The fields an override replaces. A field set to @Nothing@ is left alone; a
-- field set to @Just x@ is replaced by @x@, and for an optional field @x@ may
-- itself be @Nothing@, which clears it.
data RuntimeOverrides = RuntimeOverrides
  { -- | Replace the context.
    overrideContext :: Maybe (Maybe Value)
  , -- | Replace the store.
    overrideStore :: Maybe (Maybe Store)
  , -- | Replace the stream writer.
    overrideStreamWriter :: Maybe (Value -> IO ())
  , -- | Replace the heartbeat.
    overrideHeartbeat :: Maybe (IO ())
  , -- | Replace the previous value.
    overridePrevious :: Maybe (Maybe Value)
  , -- | Replace the execution information.
    overrideExecutionInfo :: Maybe (Maybe ExecutionInfo)
  , -- | Replace the run control.
    overrideControl :: Maybe (Maybe RunControl)
  }

-- | The overrides that change nothing.
noOverrides :: RuntimeOverrides
noOverrides = RuntimeOverrides
  { overrideContext = Nothing
  , overrideStore = Nothing
  , overrideStreamWriter = Nothing
  , overrideHeartbeat = Nothing
  , overridePrevious = Nothing
  , overrideExecutionInfo = Nothing
  , overrideControl = Nothing
  }

-- | Replace exactly the named fields of a runtime, including replacing a
-- present value with nothing; every other field is unchanged.
overrideRuntime :: RuntimeOverrides -> Runtime -> Runtime
overrideRuntime overrides runtime = Runtime
  { runtimeContext = fromMaybe (runtimeContext runtime) (overrideContext overrides)
  , runtimeStore = fromMaybe (runtimeStore runtime) (overrideStore overrides)
  , runtimeStreamWriter = fromMaybe (runtimeStreamWriter runtime) (overrideStreamWriter overrides)
  , runtimeHeartbeat = fromMaybe (runtimeHeartbeat runtime) (overrideHeartbeat overrides)
  , runtimePrevious = fromMaybe (runtimePrevious runtime) (overridePrevious overrides)
  , runtimeExecutionInfo = fromMaybe (runtimeExecutionInfo runtime) (overrideExecutionInfo overrides)
  , runtimeControl = fromMaybe (runtimeControl runtime) (overrideControl overrides)
  }

-- | Apply a change to the execution information of a runtime. It fails when
-- the runtime has no execution information.
patchExecutionInfo :: (ExecutionInfo -> ExecutionInfo) -> Runtime -> Either GraphError Runtime
patchExecutionInfo change runtime = case runtimeExecutionInfo runtime of
  Nothing -> Left (InvalidUpdateError "Execution info is not set on this runtime.")
  Just info -> Right runtime { runtimeExecutionInfo = Just (change info) }

-- | The reason of the drain request of a runtime, or 'Nothing' when the runtime
-- has no control or no drain was requested.
runtimeDrainReason :: Runtime -> IO (Maybe Text)
runtimeDrainReason runtime = case runtimeControl runtime of
  Nothing -> pure Nothing
  Just control -> readIORef (runControlDrain control)

-- | Whether a drain was requested on the run control of a runtime.
runtimeDrainRequested :: Runtime -> IO Bool
runtimeDrainRequested runtime = isJust <$> runtimeDrainReason runtime
