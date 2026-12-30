-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The declared graph schema.
--
-- A schema is an explicit list of fields: each has a name, a channel kind, an
-- optional initial value and, for a managed field, a managed-value
-- specification. The schema also says how a partial update record is read
-- into and written out of the state record. A field absent from an update
-- leaves its channel unchanged, and a field no schema declares is ignored. A
-- managed field is refused in an input or output schema, and two schemas that
-- give one field different channel kinds are refused; both errors name the
-- field.
--
-- The channel kind of a field cannot be read back from a 'Field', which hides
-- its channel type, so each field is also described by a 'FieldInfo'.
module LangGraph.Graph.Schema
  ( ChannelKind (..)
  -- ^ The kind of channel that holds a field.
  , ManagedValueSpec (..)
  -- ^ The specification of a managed value.
  , FieldInfo (..)
  -- ^ The name, channel kind and managed-value specification of one field.
  , ContextSpec (..)
  -- ^ How a context value is read from and written to JSON.
  , GraphSchema
  -- ^ A declared graph schema.
  , SchemaError (..)
  -- ^ A refused schema declaration.
  , mkGraphSchema
  -- ^ Build a schema from a state spec and the descriptions of its fields.
  , withInputSchema
  -- ^ Declare the input schema of a schema.
  , withOutputSchema
  -- ^ Declare the output schema of a schema.
  , withInputFields
  -- ^ Declare the input schema by field names.
  , withOutputFields
  -- ^ Declare the output schema by field names.
  , withContext
  -- ^ Declare the context codec of a schema.
  , withManaged
  -- ^ Declare a managed field in the state schema.
  , schemaStateSpec
  -- ^ Read the state spec of a schema.
  , schemaInitial
  -- ^ Read the initial state of a schema.
  , schemaChannels
  -- ^ Read the channel fields of a schema's state, in order.
  , schemaManaged
  -- ^ Read the managed fields of a schema's state, in order.
  , schemaInput
  -- ^ Read the input schema fields, defaulting to the state schema.
  , schemaOutput
  -- ^ Read the output schema fields, defaulting to the state schema.
  , schemaContext
  -- ^ Read the context codec of a schema.
  , withStateCodec
  -- ^ Declare how the state is written out and a partial update is read in.
  , schemaEncodeState
  -- ^ Write a state record out as JSON.
  , schemaDecodeUpdate
  -- ^ Read a partial update record from JSON.
  , schemaDecodeContext
  -- ^ Read a context value from JSON, failing with a 'GraphError'.
  , withRemainingSteps
  -- ^ Declare the @remaining_steps@ managed field and how a run fills it in.
  , schemaSetRemaining
  -- ^ Fill the remaining-step counter of a state record.
  , withUpdateHook
  -- ^ Declare the hook that completes and checks an update before it is written.
  , schemaPrepareUpdate
  -- ^ Complete and check an update against the current state.
  ) where

import Data.Aeson (Value)
import qualified Data.Aeson as Aeson
import Data.List (find)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Channels.Declare (StateSpec, assembleState)
import LangGraph.Types (GraphError (..))

-- | The kind of channel that holds a field.
data ChannelKind
  = -- | A last-value channel.
    LastValueKind
  | -- | An any-value channel.
    AnyValueKind
  | -- | A topic channel.
    TopicKind
  | -- | A binary-operator aggregate channel.
    BinaryOperatorKind
  | -- | An ephemeral-value channel.
    EphemeralValueKind
  | -- | An untracked-value channel.
    UntrackedValueKind
  | -- | A named barrier channel.
    NamedBarrierKind
  | -- | A delta channel.
    DeltaKind
  | -- | A managed value, which has no channel.
    ManagedKind
  deriving stock (Eq, Show)

-- | The specification of a managed value.
--
-- A stand-in until the task-execution change provides the full type.
data ManagedValueSpec
  = -- | The number of steps left before the recursion limit.
    RemainingStepsSpec
  deriving stock (Eq, Show)

-- | The description of one field of a schema.
data FieldInfo = FieldInfo
  { -- | The name of the field.
    infoName :: Text
  , -- | The kind of channel that holds the field.
    infoKind :: ChannelKind
  , -- | The managed-value specification, present for a managed field.
    infoManaged :: Maybe ManagedValueSpec
  }
  deriving stock (Eq, Show)

-- | How a context value is read from and written to JSON.
data ContextSpec c = ContextSpec
  { -- | Write the context as JSON.
    contextEncode :: c -> Value
  , -- | Read the context from JSON, failing with a reason.
    contextDecode :: Value -> Either Text c
  }

-- | A declared graph schema: the state spec, the described fields of the
--   state, the optional input and output fields and the context codec.
data GraphSchema s u c = GraphSchema
  { gsSpec :: StateSpec s u
  , gsState :: [FieldInfo]
  , gsInput :: Maybe [FieldInfo]
  , gsOutput :: Maybe [FieldInfo]
  , gsContext :: ContextSpec c
  , gsEncodeState :: s -> Value
  , gsDecodeUpdate :: Value -> Either Text u
  , gsPrepare :: s -> Value -> IO (Either Text Value)
  , gsRemaining :: Int -> s -> s
  }

-- | A refused schema declaration.
data SchemaError
  = -- | A managed field declared in an input or output schema, with the
    --   field name and the schema it was declared in.
    ManagedFieldNotPermitted Text Text
  | -- | A field given different channel kinds by two schemas, with the field
    --   name and the two kinds.
    ChannelKindConflict Text ChannelKind ChannelKind
  | -- | A field named in an input or output schema that the state does not
    --   declare, with the field name and the schema it was named in.
    UnknownField Text Text
  deriving stock (Eq)

-- | Show the message of a schema error, naming the field.
instance Show SchemaError where
  show (ManagedFieldNotPermitted field schema) =
    "Field " ++ Text.unpack field
      ++ ": managed values are not permitted in an " ++ Text.unpack schema ++ " schema"
  show (ChannelKindConflict field a b) =
    "Field " ++ Text.unpack field ++ " has conflicting channel kinds: "
      ++ show a ++ " and " ++ show b
  show (UnknownField field schema) =
    "Field " ++ Text.unpack field ++ " is not declared in the state schema, "
      ++ "so it cannot be used in an " ++ Text.unpack schema ++ " schema"

-- | The context codec of a schema with no context.
noContext :: ContextSpec ()
noContext = ContextSpec (const Aeson.Null) (const (Right ()))

-- | Build a schema from a state spec and the descriptions of its fields.
--
-- The input and output schemas default to the state, and there is no context.
mkGraphSchema :: StateSpec s u -> [FieldInfo] -> GraphSchema s u ()
mkGraphSchema spec infos =
  GraphSchema spec infos Nothing Nothing noContext
    (const Aeson.Null)
    (const (Left "no update codec declared for the schema"))
    (\_ v -> pure (Right v))
    (\_ st -> st)

-- | Check the fields of an input or output schema: no managed field, and no
--   channel kind that differs from the state's.
checkPart :: Text -> [FieldInfo] -> [FieldInfo] -> Either SchemaError ()
checkPart schema stateInfos = mapM_ check
  where
    check info
      | isJust (infoManaged info) || infoKind info == ManagedKind =
          Left (ManagedFieldNotPermitted (infoName info) schema)
      | otherwise = case find ((== infoName info) . infoName) stateInfos of
          Just other
            | infoKind other /= infoKind info ->
                Left (ChannelKindConflict (infoName info) (infoKind other) (infoKind info))
          _ -> Right ()

-- | Declare the input schema, refusing a managed field or a channel kind that
--   differs from the state's, naming the field.
withInputSchema :: [FieldInfo] -> GraphSchema s u c -> Either SchemaError (GraphSchema s u c)
withInputSchema infos g = do
  checkPart "input" (gsState g) infos
  pure g { gsInput = Just infos }

-- | Declare the output schema, refusing a managed field or a channel kind that
--   differs from the state's, naming the field.
withOutputSchema :: [FieldInfo] -> GraphSchema s u c -> Either SchemaError (GraphSchema s u c)
withOutputSchema infos g = do
  checkPart "output" (gsState g) infos
  pure g { gsOutput = Just infos }

-- | Resolve field names against the declared state fields, refusing a managed
--   name and a name the state does not declare.
resolveNames :: Text -> [Text] -> GraphSchema s u c -> Either SchemaError [FieldInfo]
resolveNames schema names g = mapM resolve names
  where
    resolve name = case find ((== name) . infoName) (gsState g) of
      Nothing -> Left (UnknownField name schema)
      Just info
        | isJust (infoManaged info) || infoKind info == ManagedKind ->
            Left (ManagedFieldNotPermitted name schema)
        | otherwise -> Right info

-- | Declare the input schema by field names, refusing a managed name or a name
--   the state does not declare, naming the field.
withInputFields :: [Text] -> GraphSchema s u c -> Either SchemaError (GraphSchema s u c)
withInputFields names g = do
  infos <- resolveNames "input" names g
  pure g { gsInput = Just infos }

-- | Declare the output schema by field names, refusing a managed name or a name
--   the state does not declare, naming the field.
withOutputFields :: [Text] -> GraphSchema s u c -> Either SchemaError (GraphSchema s u c)
withOutputFields names g = do
  infos <- resolveNames "output" names g
  pure g { gsOutput = Just infos }

-- | Declare the context codec of a schema.
withContext :: ContextSpec c' -> GraphSchema s u c -> GraphSchema s u c'
withContext ctx g = g { gsContext = ctx }

-- | Declare a managed field in the state schema.
withManaged :: Text -> ManagedValueSpec -> GraphSchema s u c -> GraphSchema s u c
withManaged name managed g =
  g { gsState = gsState g ++ [FieldInfo name ManagedKind (Just managed)] }

-- | Read the state spec of a schema.
schemaStateSpec :: GraphSchema s u c -> StateSpec s u
schemaStateSpec = gsSpec

-- | Read the initial state of a schema: the state assembled from its
--   channels, with the declared initial value for each empty channel.
schemaInitial :: GraphSchema s u c -> s
schemaInitial = assembleState . gsSpec

-- | Read the channel fields of a schema's state, in order.
schemaChannels :: GraphSchema s u c -> [FieldInfo]
schemaChannels g = [i | i <- gsState g, not (isJust (infoManaged i))]

-- | Read the managed fields of a schema's state, in order.
schemaManaged :: GraphSchema s u c -> [FieldInfo]
schemaManaged g = [i | i <- gsState g, isJust (infoManaged i)]

-- | Read the input schema fields, defaulting to the channel fields of the state.
schemaInput :: GraphSchema s u c -> [FieldInfo]
schemaInput g = maybe (schemaChannels g) id (gsInput g)

-- | Read the output schema fields, defaulting to the channel fields of the state.
schemaOutput :: GraphSchema s u c -> [FieldInfo]
schemaOutput g = maybe (schemaChannels g) id (gsOutput g)

-- | Read the context codec of a schema.
schemaContext :: GraphSchema s u c -> ContextSpec c
schemaContext = gsContext

-- | Declare how the state record is written out as JSON and how a partial
--   update record is read from JSON. The update decoder is expected to leave
--   out the fields the JSON does not name and to ignore fields no schema
--   declares.
withStateCodec ::
  (s -> Value) -> (Value -> Either Text u) -> GraphSchema s u c -> GraphSchema s u c
withStateCodec enc dec g = g { gsEncodeState = enc, gsDecodeUpdate = dec }

-- | Declare the @remaining_steps@ managed field, with the function that puts
--   the number of steps left before the recursion limit into a state record.
--   A run calls it each time it reads the state for a task.
withRemainingSteps :: (Int -> s -> s) -> GraphSchema s u c -> GraphSchema s u c
withRemainingSteps set g = (withManaged "remaining_steps" RemainingStepsSpec g) { gsRemaining = set }

-- | Put the number of steps left into a state record; a schema that declares
--   no remaining-steps field leaves the record as it is.
schemaSetRemaining :: GraphSchema s u c -> Int -> s -> s
schemaSetRemaining = gsRemaining

-- | Declare the hook that runs on the JSON update a node returned, before it
--   is decoded and written: it receives the current state and returns the
--   completed update, such as one with identifiers filled in, or a reason to
--   refuse it. The default hook returns the update unchanged.
withUpdateHook ::
  (s -> Value -> IO (Either Text Value)) -> GraphSchema s u c -> GraphSchema s u c
withUpdateHook hook g = g { gsPrepare = hook }

-- | Complete and check a JSON update against the current state with the
--   declared hook, failing with an 'InvalidUpdateError' when it is refused.
schemaPrepareUpdate :: GraphSchema s u c -> s -> Value -> IO (Either GraphError Value)
schemaPrepareUpdate g st v = either (Left . InvalidUpdateError) Right <$> gsPrepare g st v

-- | Write a state record out as JSON with the declared state codec.
schemaEncodeState :: GraphSchema s u c -> s -> Value
schemaEncodeState = gsEncodeState

-- | Read a partial update record from JSON, failing with an
--   'InvalidUpdateError' when the value does not decode.
schemaDecodeUpdate :: GraphSchema s u c -> Value -> Either GraphError u
schemaDecodeUpdate g v = either (Left . InvalidUpdateError . failure) Right (gsDecodeUpdate g v)
  where
    failure reason = "Cannot decode the update: " <> reason

-- | Read a context value from JSON, failing with an 'InvalidUpdateError' when
--   the value does not decode.
schemaDecodeContext :: GraphSchema s u c -> Value -> Either GraphError c
schemaDecodeContext g v =
  either (Left . InvalidUpdateError . failure) Right (contextDecode (gsContext g) v)
  where
    failure reason = "Cannot decode the context: " <> reason
