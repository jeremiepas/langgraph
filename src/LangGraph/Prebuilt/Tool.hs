-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The tool port of the prebuilt agent.
--
-- A tool is a record of values: a name, a description, a JSON input schema,
-- its injected arguments, a return-directly flag and a call from the JSON
-- arguments to a result or an error. A tool may declare the whole state, one
-- state field, the store, the runtime or the call identifier as injected;
-- such arguments are left out of the input schema and overwrite any value
-- the model supplied.
--
-- No type class is involved: a caller builds a 'Tool' with a record literal.
module LangGraph.Prebuilt.Tool
  ( InjectedArg (..)
  , injectedParam
  , Tool (..)
  , ToolContext (..)
  , ToolResult (..)
  , ToolFailure (..)
  , mkTool
  , stripInjectedSchema
  ) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Text (Text)
import Data.Vector qualified as V
import LangGraph.Store.Base (Store)
import LangGraph.Types (Command, Runtime)

-- | An argument the tool node fills in instead of the model. Each constructor
-- carries the name of the tool parameter that receives the value.
data InjectedArg
  = -- | The whole state of the current run.
    InjectState !Text
  | -- | One named field of the state: the parameter, then the field name.
    InjectStateField !Text !Text
  | -- | The store of the current run.
    InjectStore !Text
  | -- | The runtime of the current run.
    InjectRuntime !Text
  | -- | The identifier of the tool call being executed.
    InjectCallId !Text
  deriving (Eq, Show)

-- | The name of the tool parameter an injected argument fills.
injectedParam :: InjectedArg -> Text
injectedParam arg = case arg of
  InjectState p -> p
  InjectStateField p _ -> p
  InjectStore p -> p
  InjectRuntime p -> p
  InjectCallId p -> p

-- | The values a tool node injects into one tool call.
data ToolContext = ToolContext
  { -- | The state of the current run, when the node has one.
    toolContextState :: Maybe Value
  , -- | The store of the current run, when there is one.
    toolContextStore :: Maybe Store
  , -- | The runtime of the current run.
    toolContextRuntime :: Runtime
  , -- | The identifier of the call being executed.
    toolContextCallId :: Text
  }

-- | What a tool returns.
data ToolResult
  = -- | A text result.
    ToolText !Text
  | -- | A structured JSON result.
    ToolJson !Value
  | -- | A command.
    ToolCommand !Command
  | -- | A list of commands, in order.
    ToolCommands [Command]
  deriving (Eq, Show)

-- | Why a tool call failed.
data ToolFailure
  = -- | The arguments do not fit the tool: the error text.
    ToolInvalidArguments !Text
  | -- | The tool raised: the exception kind, then the message.
    ToolRaised !Text !Text
  deriving (Eq, Show)

-- | A tool as a record of values.
data Tool = Tool
  { -- | The tool name the model calls.
    toolName :: Text
  , -- | The description shown to the model.
    toolDescription :: Text
  , -- | The JSON input schema, without the injected arguments.
    toolInputSchema :: Value
  , -- | The injected arguments, in declaration order.
    toolInjectedArgs :: [InjectedArg]
  , -- | Whether the agent ends after this tool instead of calling the model.
    toolReturnDirect :: Bool
  , -- | Run the tool on the JSON arguments (injected ones already overwritten
    --   by the caller) and the injected values.
    toolCall :: ToolContext -> Value -> IO (Either ToolFailure ToolResult)
  }

-- | Build a tool that does not return directly. The injected arguments are
-- removed from the given input schema.
mkTool
  :: Text
  -> Text
  -> Value
  -> [InjectedArg]
  -> (ToolContext -> Value -> IO (Either ToolFailure ToolResult))
  -> Tool
mkTool name description schema injected call = Tool
  { toolName = name
  , toolDescription = description
  , toolInputSchema = stripInjectedSchema injected schema
  , toolInjectedArgs = injected
  , toolReturnDirect = False
  , toolCall = call
  }

-- | Remove the injected parameters from the @properties@ and @required@ of a
-- JSON object schema; any other schema is returned unchanged.
stripInjectedSchema :: [InjectedArg] -> Value -> Value
stripInjectedSchema injected (Object schema) = Object (KeyMap.mapWithKey strip schema)
  where
    keys = map (Key.fromText . injectedParam) injected
    strip k v
      | k == Key.fromText "properties", Object props <- v = Object (foldr KeyMap.delete props keys)
      | k == Key.fromText "required", Array xs <- v =
          Array (V.filter (\x -> not (any (\p -> x == String (injectedParam p)) injected)) xs)
      | otherwise = v
stripInjectedSchema _ schema = schema
