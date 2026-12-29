{-# LANGUAGE TypeFamilies #-}

module LangGraph.Graph.SchemaSpec (spec) where

import Data.Aeson
  (Result (..), Value (Number, Object), fromJSON, object, toJSON, (.=))
import qualified Data.Aeson.KeyMap as KeyMap
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Channels.Declare
  ( StateSpec
  , assembleState
  , mkField
  , mkStateSpec
  , stepChannels
  )
import LangGraph.Channels.LastValue (LastValue, newLastValue)
import LangGraph.Channels.Topic (Topic, newTopic)
import LangGraph.Checkpoint.Serde.Base (defaultSerdeConfig, loadsTyped)
import LangGraph.Checkpoint.Serde.JsonPlus ()
import LangGraph.Graph.Schema
import qualified LangGraph.Types as Types
import Test.Hspec (Spec, describe, it, shouldBe)

-- | A two-field state: a counter and a list of tags.
data State = State {stateCount :: Int, stateTags :: [Text]}
  deriving (Eq, Show)

-- | The update of one step.
data Update = Update
  { updateCount :: Maybe [Types.ChannelUpdate Int]
  , updateTags :: Maybe [[Text]]
  }

-- | The state spec of the test state.
stateSpec :: StateSpec State Update
stateSpec = mkStateSpec (State 0 [])
  [ mkField "count" (newLastValue "count" :: LastValue Int)
      (\s v -> s {stateCount = v}) 0 updateCount (loadsTyped defaultSerdeConfig)
  , mkField "tags" (newTopic :: Topic Text)
      (\s v -> s {stateTags = v}) [] updateTags (loadsTyped defaultSerdeConfig)
  ]

-- | The field descriptions of the test state.
infos :: [FieldInfo]
infos = [FieldInfo "count" LastValueKind Nothing, FieldInfo "tags" TopicKind Nothing]

-- | A context codec for an integer.
intContext :: ContextSpec Int
intContext = ContextSpec toJSON $ \v -> case v of
  Number n -> Right (round n)
  _ -> Left "not a number"

-- | Write the test state as a JSON object.
encodeState :: State -> Value
encodeState (State c t) = object ["count" .= c, "tags" .= t]

-- | Read an update from a JSON object: only the named, declared fields are
--   read; any other key is ignored.
decodeUpdate :: Value -> Either Text Update
decodeUpdate (Object o) = do
  count <- case KeyMap.lookup "count" o of
    Nothing -> Right Nothing
    Just (Number n) -> Right (Just [Types.ChannelUpdateValue (round n)])
    Just _ -> Left "count is not a number"
  tags <- case KeyMap.lookup "tags" o of
    Nothing -> Right Nothing
    Just v -> case fromJSON v of
      Success ts -> Right (Just [ts])
      Error e -> Left (Text.pack e)
  Right (Update count tags)
decodeUpdate _ = Left "an update must be an object"

spec :: Spec
spec = describe "LangGraph.Graph.Schema" $ do
  let schema = withStateCodec encodeState decodeUpdate (mkGraphSchema stateSpec infos)
  it "a state round-trips through the state boundary" $ do
    let st = State 3 ["a", "b"]
        enc = schemaEncodeState schema st
    enc `shouldBe` object ["count" .= (3 :: Int), "tags" .= ["a", "b" :: Text]]
    case schemaDecodeUpdate schema enc of
      Left err -> fail (show err)
      Right upd -> case stepChannels (schemaStateSpec schema) upd of
        Left err -> fail (show err)
        Right (next, _) -> assembleState next `shouldBe` st
  it "a decoded update writes only the fields it names" $
    case schemaDecodeUpdate schema (object ["count" .= (2 :: Int)]) of
      Left err -> fail (show err)
      Right upd -> case stepChannels (schemaStateSpec schema) upd of
        Left err -> fail (show err)
        Right (next, _) -> assembleState next `shouldBe` State 2 []
  it "a decoded update naming an undeclared field ignores it" $
    case schemaDecodeUpdate schema (object ["count" .= (2 :: Int), "notes" .= ("ignored" :: Text)]) of
      Left err -> fail (show err)
      Right upd -> case stepChannels (schemaStateSpec schema) upd of
        Left err -> fail (show err)
        Right (next, _) -> assembleState next `shouldBe` State 2 []
  it "a value that does not decode is a graph error" $ do
    either Just (const Nothing) (schemaDecodeUpdate schema (toJSON ("x" :: Text)))
      `shouldBe` Just (Types.InvalidUpdateError "Cannot decode the update: an update must be an object")
    schemaDecodeContext (withContext intContext schema) (toJSON ("x" :: Text))
      `shouldBe` Left (Types.InvalidUpdateError "Cannot decode the context: not a number")
    schemaDecodeContext (withContext intContext schema) (toJSON (4 :: Int)) `shouldBe` Right 4
  it "reports its initial state, channels and context codec" $ do
    schemaInitial schema `shouldBe` State 0 []
    map infoName (schemaChannels schema) `shouldBe` ["count", "tags"]
    map infoKind (schemaInput schema) `shouldBe` [LastValueKind, TopicKind]
    map infoName (schemaOutput schema) `shouldBe` ["count", "tags"]
    contextDecode (schemaContext schema) (toJSON (1 :: Int)) `shouldBe` Right ()
    let withCtx = withContext intContext schema
    contextEncode (schemaContext withCtx) 7 `shouldBe` toJSON (7 :: Int)
    contextDecode (schemaContext withCtx) (toJSON (7 :: Int)) `shouldBe` Right 7
  it "an update writes only the fields it names" $
    case stepChannels (schemaStateSpec schema) (Update (Just [Types.ChannelUpdateValue 2]) Nothing) of
      Left err -> fail (show err)
      Right (next, _) -> assembleState next `shouldBe` State 2 []
  it "a managed field is refused in an input schema" $ do
    let managed = FieldInfo "remaining_steps" ManagedKind (Just RemainingStepsSpec)
        base = withManaged "remaining_steps" RemainingStepsSpec schema
    map infoName (schemaManaged base) `shouldBe` ["remaining_steps"]
    fmap (map infoName . schemaInput) (withInputSchema [managed] base)
      `shouldBe` Left (ManagedFieldNotPermitted "remaining_steps" "input")
    show (ManagedFieldNotPermitted "remaining_steps" "input")
      `shouldBe` "Field remaining_steps: managed values are not permitted in an input schema"
    fmap (const ()) (withOutputSchema [managed] base)
      `shouldBe` Left (ManagedFieldNotPermitted "remaining_steps" "output")
  it "input and output fields are checked against the declared channels" $ do
    let base = withManaged "remaining_steps" RemainingStepsSpec schema
    fmap (map infoName . schemaInput) (withInputFields ["tags"] base) `shouldBe` Right ["tags"]
    fmap (map infoName . schemaOutput) (withOutputFields ["count", "tags"] base)
      `shouldBe` Right ["count", "tags"]
    fmap (const ()) (withInputFields ["ghost"] base) `shouldBe` Left (UnknownField "ghost" "input")
    fmap (const ()) (withOutputFields ["ghost"] base) `shouldBe` Left (UnknownField "ghost" "output")
    show (UnknownField "ghost" "input")
      `shouldBe` "Field ghost is not declared in the state schema, so it cannot be used in an input schema"
  it "a managed name is refused in input and output fields" $ do
    let base = withManaged "remaining_steps" RemainingStepsSpec schema
    fmap (const ()) (withInputFields ["count", "remaining_steps"] base)
      `shouldBe` Left (ManagedFieldNotPermitted "remaining_steps" "input")
    fmap (const ()) (withOutputFields ["remaining_steps"] base)
      `shouldBe` Left (ManagedFieldNotPermitted "remaining_steps" "output")
  it "two schemas giving a field different channel kinds are refused" $
    fmap (const ()) (withInputSchema [FieldInfo "count" TopicKind Nothing] schema)
      `shouldBe` Left (ChannelKindConflict "count" LastValueKind TopicKind)
