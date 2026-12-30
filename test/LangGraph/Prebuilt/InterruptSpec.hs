{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.InterruptSpec (spec) where

import Data.Aeson (Value (String))
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Either (isLeft)
import LangGraph.Prebuilt.Interrupt
import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)

-- | The tests of the human-review records.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Interrupt" $ do
  let args = KeyMap.fromList [("command", String "ls")]
      request = ActionRequest {arAction = "run_command", arArgs = args}

  it "a complete interrupt request round-trips" $ do
    let config = HumanInterruptConfig True True True True
        interrupt =
          HumanInterrupt
            { hiActionRequest = request
            , hiConfig = config
            , hiDescription = Just "Please review"
            }
    arAction (hiActionRequest interrupt) `shouldBe` "run_command"
    arArgs (hiActionRequest interrupt) `shouldBe` args
    let c = hiConfig interrupt
    (hicAllowIgnore c, hicAllowRespond c, hicAllowEdit c, hicAllowAccept c)
      `shouldBe` (True, True, True, True)
    hiDescription interrupt `shouldBe` Just "Please review"

  it "the configuration flags are independent" $ do
    let c = HumanInterruptConfig False True False True
    (hicAllowIgnore c, hicAllowRespond c, hicAllowEdit c, hicAllowAccept c)
      `shouldBe` (False, True, False, True)

  it "an edit response carries an action request" $ do
    let edit = HumanEdit request
    humanResponseKind edit `shouldBe` KindEdit
    humanResponsePayload edit `shouldBe` Just (PayloadAction request)
    mkHumanResponse KindEdit (Just (PayloadAction request)) `shouldBe` Right edit

  it "an accept response with text cannot be built" $ do
    mkHumanResponse KindAccept (Just (PayloadText "yes")) `shouldSatisfy` isLeft
    mkHumanResponse KindAccept Nothing `shouldBe` Right HumanAccept

  it "a payload that does not match its kind is refused" $ do
    mkHumanResponse KindIgnore (Just (PayloadText "x")) `shouldSatisfy` isLeft
    mkHumanResponse KindResponse Nothing `shouldSatisfy` isLeft
    mkHumanResponse KindResponse (Just (PayloadAction request)) `shouldSatisfy` isLeft
    mkHumanResponse KindEdit (Just (PayloadText "x")) `shouldSatisfy` isLeft
    mkHumanResponse KindEdit Nothing `shouldSatisfy` isLeft

  it "a text response carries its text" $ do
    humanResponsePayload (HumanRespond "hello") `shouldBe` Just (PayloadText "hello")
    humanResponsePayload HumanIgnore `shouldBe` Nothing
