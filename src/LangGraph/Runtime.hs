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
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
module LangGraph.Runtime
  ( Runtime (..)
  , ExecutionInfo (..)
  , RunControl (..)
  ) where

import LangGraph.Types (ExecutionInfo (..), RunControl (..), Runtime (..))
