module LangGraph.Graph.StateSpec (spec) where

import Data.Aeson (Value (Null))
import LangGraph.Channels.Declare (mkStateSpec)
import LangGraph.Graph.Schema (GraphSchema, mkGraphSchema)
import LangGraph.Graph.State
import LangGraph.Types (mkTimeoutPolicy)
import Test.Hspec (Spec, describe, expectationFailure, it, shouldBe)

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
        g = setNodeDefaults noDefaults {defaultTimeout = Just dflt} g1
    [(n, nodeTimeout x) | (n, x) <- resolvedNodes g]
      `shouldBe` [("own", Just own), ("plain", Just dflt)]
  where
    ok' = either (error . show) id
