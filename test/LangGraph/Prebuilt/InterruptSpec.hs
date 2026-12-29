{-# LANGUAGE OverloadedStrings #-}
module LangGraph.Prebuilt.InterruptSpec (spec) where

import Test.Hspec (Spec, describe, it, shouldBe, shouldSatisfy)
import LangGraph.Prebuilt.Interrupt
import Data.Aeson (Value (String, Null))
import Data.List (nub)

-- | The tests of the human-review interrupt types.
spec :: Spec
spec = describe "LangGraph.Prebuilt.Interrupt" $ do
  describe "ActionRequest" $ do
    it "carries the name, arguments and description of the action" $ do
      let args = Null
          request = ActionRequest {arAction = "send_email", arArgs = args, arDescription = "Sends an email."}
      arAction request `shouldBe` "send_email"
      arArgs request `shouldBe` args
      arDescription request `shouldBe` "Sends an email."

    it "compares two requests by their fields" $ do
      let args = String "{\"recipient\": \"sam@example.com\"}"
          request = ActionRequest {arAction = "send_email", arArgs = args, arDescription = "Sends an email."}
          other = request {arDescription = "Something else."}
      request `shouldBe` request
      (request == other) `shouldBe` False

  describe "HumanInterruptConfig" $ do
    it "defaults to no restriction of the actions the reviewer may take" $ do
      let config = HumanInterruptConfig Nothing Nothing Nothing
      hicAllowAccept config `shouldBe` Nothing
      hicAllowEdit config `shouldBe` Nothing
      hicAllowRespond config `shouldBe` Nothing

    it "carries the allow and edit lists and whether the reviewer may respond" $ do
      let config = HumanInterruptConfig (Just ["a", "b", "c"]) (Just ["a", "b"]) (Just True)
      hicAllowAccept config `shouldSatisfy` (\l -> l == Just ["a", "b", "c"])
      hicAllowEdit config `shouldSatisfy` (\l -> l == Just ["a", "b"])
      hicAllowRespond config `shouldSatisfy` (== Just True)

  describe "HumanInterrupt" $ do
    it "carries the action requests and the configuration" $ do
      let args = Null
          request = ActionRequest {arAction = "send_email", arArgs = args, arDescription = "Sends an email."}
          interrupt = HumanInterrupt {hiActionRequest = [request], hiConfig = Nothing}
      hiActionRequest interrupt `shouldBe` [request]
      hiConfig interrupt `shouldBe` Nothing

  describe "HumanResponse" $ do
    it "carries an approval with optional arguments and comment" $ do
      let response = HiApprove (Just "approved args") (Just "looks good")
      response `shouldBe` HiApprove (Just "approved args") (Just "looks good")
      response `shouldSatisfy` isApproval

    it "carries a rejection with its comment" $ do
      let response = HiReject (Just "not allowed")
      response `shouldBe` HiReject (Just "not allowed")
      response `shouldSatisfy` isRejection

    it "carries a free-form response" $ do
      let response = HiRespond (String "The weather is sunny.")
      response `shouldBe` HiRespond (String "The weather is sunny.")
      response `shouldSatisfy` isFreeForm

  describe "HumanResponse" $ do
    it "distinguishes the three answers of the reviewer" $ do
      let responses = [HiApprove Nothing Nothing, HiReject Nothing, HiRespond Null]
      length (nub responses) `shouldBe` 3

-- | Whether a response is an approval.
isApproval :: HumanResponse -> Bool
isApproval HiApprove {} = True
isApproval _ = False

-- | Whether a response is a rejection.
isRejection :: HumanResponse -> Bool
isRejection HiReject {} = True
isRejection _ = False

-- | Whether a response is a free-form response.
isFreeForm :: HumanResponse -> Bool
isFreeForm HiRespond {} = True
isFreeForm _ = False
