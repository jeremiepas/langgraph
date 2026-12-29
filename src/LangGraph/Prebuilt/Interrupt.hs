-- | Human-in-the-loop interruption types.
--
-- A node surfaces a request to a human with 'HumanInterrupt', the human
-- answers with a 'HumanResponse'. The optional 'HumanInterruptConfig' of a
-- node decides whether the interrupt exposes an allowlist of tools the human
-- may accept, an edit list of tools the human may edit, and an argument
-- description. An 'ActionRequest' is the tool call awaiting the human review.
-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.

-- |
-- The human-in-the-loop interruption types.

module LangGraph.Prebuilt.Interrupt
  ( HumanInterruptConfig (..)
  , ActionRequest (..)
  , HumanInterrupt (..)
  , HumanResponse (..)
  ) where

import Data.Aeson (Value)
import Data.Text (Text)

-- | The human-review interrupt configuration of a node.
--
-- The configuration mirrors the Python @HumanInterruptConfig@ metadata: it
-- controls which tool calls the reviewer may accept, edit, or respond to from
-- the interrupt payload. All three lists are optional; each entry is the name
-- of a tool for which the corresponding action is allowed.
data HumanInterruptConfig = HumanInterruptConfig
  { -- | The tool calls the reviewer may accept from interrupts raised by a
    --   node with this configuration, or 'Nothing' when any tool call may be
    --   accepted.
    hicAllowAccept :: Maybe [Text]
  , -- | The tool calls the reviewer may edit before resuming, or 'Nothing'
    --   when no tool call may be edited.
    hicAllowEdit :: Maybe [Text]
  , -- | Whether the reviewer may respond to the interrupt instead of
    --   accepting, editing, or ignoring it, or 'Nothing' to default to
    --   'True'.
    hicAllowRespond :: Maybe Bool
  }
  deriving (Eq, Show)

-- | A request to review a tool call, sent by 'HumanInterrupt'.
--
-- This mirrors the Python @ActionRequest@ payload. It carries the name of the
-- tool that made the call, the JSON arguments of the call, and a description
-- of what the call will do.
data ActionRequest = ActionRequest
  { arAction :: Text
    -- ^ The name of the tool making the request.
  , arArgs :: Value
    -- ^ The JSON arguments of the tool call.
  , arDescription :: Text
    -- ^ A description of what the tool call does, shown to the reviewer.
  }
  deriving (Eq, Show)

-- | An interrupt that asks a human to review an 'ActionRequest'.
--
-- A node raises this with its human‑review 'HumanInterruptConfig' and the
-- action requests awaiting review.
data HumanInterrupt = HumanInterrupt
  { hiActionRequest :: [ActionRequest]
    -- ^ The action requests awaiting review, in request order.
  , hiConfig :: Maybe HumanInterruptConfig
    -- ^ The review configuration, or 'Nothing' when the node has none.
  }
  deriving (Eq, Show)

-- | A human's answer to a 'HumanInterrupt'.
--
-- In the Python @langgraph.types@ module the payload is a dictionary; here it
-- is a sum type to avoid parsing free‑form JSON. It carries the answer to the
-- pending action request.
data HumanResponse
  = -- | The human accepted the pending action, optionally rewriting its
    --   arguments, with a comment shown to the requester.
    HiApprove !(Maybe Text) !(Maybe Text)
  | -- | The human rejected the pending action, with a comment explaining why.
    HiReject !(Maybe Text)
  | -- | The human answered the interrupt with a free‑form payload.
    --   The payload mirrors the @args@ of the Python @Response@ dictionary.
    HiRespond !Value
  deriving (Eq, Show)

