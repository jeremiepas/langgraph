{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.ToolSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Test.Hspec (Spec, describe, it, shouldBe)
import LangGraph.Prebuilt.Tool

schema :: Value
schema = object
  [ "type" .= String "object"
  , "properties" .= object ["a" .= object [], "state" .= object [], "store" .= object []]
  , "required" .= [String "a", String "state"]
  ]

-- | The tests of the tool port.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Tool" $ do
  it "builds a tool record without a type class" $ do
    let t = Tool "t" "d" schema [] True (\_ _ -> pure (Right (ToolText "ok")))
    toolName t `shouldBe` "t"
    toolReturnDirect t `shouldBe` True
  it "lists the injected arguments in declaration order" $ do
    let injected = [InjectState "state", InjectStateField "bar" "bar", InjectStore "store", InjectCallId "id"]
        t = mkTool "t" "d" schema injected (\_ _ -> pure (Right (ToolJson Null)))
    toolInjectedArgs t `shouldBe` injected
    map injectedParam (toolInjectedArgs t) `shouldBe` ["state", "bar", "store", "id"]
  it "leaves injected arguments out of the input schema" $ do
    let t = mkTool "t" "d" schema [InjectState "state", InjectStore "store"] (\_ _ -> pure (Right (ToolText "")))
    toolInputSchema t `shouldBe` object
      [ "type" .= String "object"
      , "properties" .= object ["a" .= object []]
      , "required" .= [String "a"]
      ]
