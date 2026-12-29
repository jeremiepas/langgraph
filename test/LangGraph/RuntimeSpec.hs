module LangGraph.RuntimeSpec (spec) where

import qualified Data.Aeson as Aeson
import Data.Maybe (isJust, isNothing)
import LangGraph.Runtime (ExecutionInfo (..), Runtime (..))
import LangGraph.Types (RunConfig (..))
import LangGraph.Types.Config (defaultRunConfig, mergeConfigs)
import Test.Hspec (Spec, describe, it, shouldBe)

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
