module LangGraph.RuntimeSpec (spec) where

import qualified Data.Aeson as Aeson
import Data.Maybe (isJust, isNothing)
import Data.IORef (modifyIORef, newIORef, readIORef)
import Data.List (isInfixOf)
import LangGraph.Runtime
import LangGraph.Types (RunConfig (..))
import LangGraph.Types.Config (defaultRunConfig, mergeConfigs)
import Test.Hspec (Spec, describe, it, shouldBe, shouldReturn, shouldSatisfy)

-- | A runtime with every field absent and no-op callbacks.
emptyRuntime :: Runtime
emptyRuntime = Runtime
  { runtimeContext = Nothing
  , runtimeStore = Nothing
  , runtimeStreamWriter = \_ -> pure ()
  , runtimeHeartbeat = pure ()
  , runtimePrevious = Nothing
  , runtimeExecutionInfo = Nothing
  , runtimeControl = Nothing
  }

-- | The tests of the runtime declarations and the runtime field of the run configuration.
spec :: Spec
spec = describe "LangGraph.Runtime declarations" $ do
  it "leaves the runtime absent in the default configuration" $
    isNothing (configRuntime defaultRunConfig) `shouldBe` True
  it "builds a runtime with the seven runtime fields" $ do
    let runtime = emptyRuntime
          { runtimeExecutionInfo = Just info
          }
        info = ExecutionInfo
          { executionCheckpointId = Nothing
          , executionCheckpointNs = ""
          , executionTaskId = "t"
          , executionThreadId = Just "th"
          , executionRunId = Nothing
          , executionNodeAttempt = 1
          , executionNodeFirstAttemptTime = Nothing
          }
    isNothing (runtimeContext runtime) `shouldBe` True
    isNothing (runtimeStore runtime) `shouldBe` True
    isNothing (runtimePrevious runtime) `shouldBe` True
    isNothing (runtimeControl runtime) `shouldBe` True
    runtimeStreamWriter runtime Aeson.Null
    runtimeHeartbeat runtime
    runtimeExecutionInfo runtime `shouldBe` Just info
  it "carries the runtime of the right-hand configuration through a merge" $ do
    let withRuntime = defaultRunConfig { configRuntime = Just emptyRuntime }
    isJust (configRuntime (mergeConfigs [defaultRunConfig, withRuntime])) `shouldBe` True
    isJust (configRuntime (mergeConfigs [withRuntime, defaultRunConfig])) `shouldBe` True
    isNothing (configRuntime (mergeConfigs [defaultRunConfig, defaultRunConfig])) `shouldBe` True
  it "the default runtime accepts writes silently" $ do
    runtimeStreamWriter defaultRuntime (Aeson.String "x")
    runtimeHeartbeat defaultRuntime
    runtimeDrainRequested defaultRuntime `shouldReturn` False
    runtimeDrainReason defaultRuntime `shouldReturn` Nothing
  it "execution information starts absent" $ do
    runtimeExecutionInfo defaultRuntime `shouldBe` Nothing
    either show (const "ok") (patchExecutionInfo id defaultRuntime)
      `shouldSatisfy` ("not set" `isInfixOf`)
    let patched = patchExecutionInfo (\i -> i { executionNodeAttempt = 2 })
                    defaultRuntime { runtimeExecutionInfo = Just sampleInfo }
    fmap (fmap executionNodeAttempt . runtimeExecutionInfo) patched `shouldBe` Right (Just 2)
  it "a merge takes the newer context but keeps an older one when absent" $ do
    let withCtx c = defaultRuntime { runtimeContext = Just (Aeson.String c) }
        first = mergeRuntime (withCtx "abc") (withCtx "def")
        second = mergeRuntime first defaultRuntime
    runtimeContext first `shouldBe` Just (Aeson.String "def")
    runtimeContext second `shouldBe` Just (Aeson.String "def")
    runtimeContext (mergeRuntime (withCtx "abc") defaultRuntime)
      `shouldBe` Just (Aeson.String "abc")
  it "a merge keeps the run control" $ do
    ref <- newIORef (Just "stop")
    let control = RunControl ref
        held = defaultRuntime { runtimeControl = Just control }
    (runtimeControl (mergeRuntime held defaultRuntime) == Just control) `shouldBe` True
    runtimeDrainReason (mergeRuntime held defaultRuntime) `shouldReturn` Just "stop"
  it "overrides exactly the named fields, including back to nothing" $ do
    let seed = defaultRuntime
          { runtimeContext = Just (Aeson.String "abc")
          , runtimePrevious = Just (Aeson.Number 1)
          }
        cleared = overrideRuntime noOverrides { overrideContext = Just Nothing } seed
        replaced = overrideRuntime noOverrides { overridePrevious = Just (Just (Aeson.Number 2)) } seed
    runtimeContext cleared `shouldBe` Nothing
    runtimePrevious cleared `shouldBe` Just (Aeson.Number 1)
    runtimeContext replaced `shouldBe` Just (Aeson.String "abc")
    runtimePrevious replaced `shouldBe` Just (Aeson.Number 2)
  it "a body reads the run-scoped context, writer and execution info from a configuration (the graph run is in RunSpec)" $ do
    written <- newIORef []
    let runtime = defaultRuntime
          { runtimeContext = Just (Aeson.String "ctx")
          , runtimeStreamWriter = \v -> modifyIORef written (v :)
          , runtimeExecutionInfo = Just sampleInfo
          }
        config = configWithRuntime runtime defaultRunConfig
        -- a node body: reads the runtime from its configuration and writes it into the state
        node cfg = do
          let rt = runtimeFromConfig cfg
          runtimeStreamWriter rt (Aeson.String "chunk")
          pure (runtimeContext rt, isNothing (runtimeStore rt), executionTaskId <$> runtimeExecutionInfo rt)
    state <- node config
    state `shouldBe` (Just (Aeson.String "ctx"), True, Just "t")
    readIORef written `shouldReturn` [Aeson.String "chunk"]
    -- the right-hand runtime survives a configuration merge
    isJust (configRuntime (mergeConfigs [defaultRunConfig, config])) `shouldBe` True
  it "builds a runtime from a configuration" $ do
    isNothing (runtimeStore (runtimeFromConfig defaultRunConfig)) `shouldBe` True
    runtimeContext (runtimeFromConfig defaultRunConfig { configRuntime = Just base }) `shouldBe` Just (Aeson.Bool True)
  where
    base = defaultRuntime { runtimeContext = Just (Aeson.Bool True) }
    sampleInfo = ExecutionInfo
      { executionCheckpointId = Nothing
      , executionCheckpointNs = ""
      , executionTaskId = "t"
      , executionThreadId = Nothing
      , executionRunId = Nothing
      , executionNodeAttempt = 1
      , executionNodeFirstAttemptTime = Nothing
      }
