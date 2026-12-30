-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The human-review records of the prebuilt agent.
--
-- A node surfaces a 'HumanInterrupt' to a human: the 'ActionRequest' under
-- review, the 'HumanInterruptConfig' flags that say which answers are
-- allowed, and an optional description. The human answers with a
-- 'HumanResponse'.
--
-- Every record has required fields, so a record that leaves one out does not
-- build. A 'HumanResponse' is a sum whose constructors carry exactly the
-- payload of their kind, so an accept response with text cannot be
-- constructed; 'mkHumanResponse' checks a dynamic kind and payload pair.
module LangGraph.Prebuilt.Interrupt
  ( HumanInterruptConfig (..)
  , ActionRequest (..)
  , HumanInterrupt (..)
  , HumanResponse (..)
  , HumanResponseKind (..)
  , HumanPayload (..)
  , humanResponseKind
  , humanResponsePayload
  , mkHumanResponse
  ) where

import Data.Aeson (Object)
import Data.Text (Text)

-- | Which answers a human may give to a 'HumanInterrupt'. The four flags are
-- independent.
data HumanInterruptConfig = HumanInterruptConfig
  { hicAllowIgnore :: !Bool
    -- ^ Whether the human may ignore the action.
  , hicAllowRespond :: !Bool
    -- ^ Whether the human may answer with text.
  , hicAllowEdit :: !Bool
    -- ^ Whether the human may edit the action request.
  , hicAllowAccept :: !Bool
    -- ^ Whether the human may accept the action as requested.
  }
  deriving (Eq, Show)

-- | The action under review: its name and its argument object.
data ActionRequest = ActionRequest
  { arAction :: !Text
    -- ^ The name of the action, for example a tool name.
  , arArgs :: !Object
    -- ^ The arguments of the action.
  }
  deriving (Eq, Show)

-- | An interrupt that asks a human to review an action.
data HumanInterrupt = HumanInterrupt
  { hiActionRequest :: !ActionRequest
    -- ^ The action under review.
  , hiConfig :: !HumanInterruptConfig
    -- ^ The answers the human may give.
  , hiDescription :: !(Maybe Text)
    -- ^ An optional description shown to the human.
  }
  deriving (Eq, Show)

-- | A human's answer to a 'HumanInterrupt'. Each constructor carries the
-- payload of its kind and nothing else.
data HumanResponse
  = -- | Accept the action as requested; no payload.
    HumanAccept
  | -- | Ignore the action; no payload.
    HumanIgnore
  | -- | Answer with text.
    HumanRespond !Text
  | -- | Edit the action: the payload is the edited action request.
    HumanEdit !ActionRequest
  deriving (Eq, Show)

-- | The kind of a 'HumanResponse'.
data HumanResponseKind
  = KindAccept
  | KindIgnore
  | KindResponse
  | KindEdit
  deriving (Eq, Show, Enum, Bounded)

-- | A response payload, as supplied next to a kind.
data HumanPayload
  = -- | The text of a response.
    PayloadText !Text
  | -- | The action request of an edit.
    PayloadAction !ActionRequest
  deriving (Eq, Show)

-- | The kind of a response.
humanResponseKind :: HumanResponse -> HumanResponseKind
humanResponseKind r = case r of
  HumanAccept -> KindAccept
  HumanIgnore -> KindIgnore
  HumanRespond _ -> KindResponse
  HumanEdit _ -> KindEdit

-- | The payload of a response: absent for accept and ignore, text for a
-- response and an action request for an edit.
humanResponsePayload :: HumanResponse -> Maybe HumanPayload
humanResponsePayload r = case r of
  HumanAccept -> Nothing
  HumanIgnore -> Nothing
  HumanRespond t -> Just (PayloadText t)
  HumanEdit a -> Just (PayloadAction a)

-- | Build a response from a kind and a payload, refusing a payload that does
-- not match the kind. The error names the kind.
mkHumanResponse :: HumanResponseKind -> Maybe HumanPayload -> Either Text HumanResponse
mkHumanResponse kind payload = case (kind, payload) of
  (KindAccept, Nothing) -> Right HumanAccept
  (KindIgnore, Nothing) -> Right HumanIgnore
  (KindResponse, Just (PayloadText t)) -> Right (HumanRespond t)
  (KindEdit, Just (PayloadAction a)) -> Right (HumanEdit a)
  _ -> Left ("payload does not match the human response kind " <> kindName kind)
  where
    kindName k = case k of
      KindAccept -> "accept"
      KindIgnore -> "ignore"
      KindResponse -> "response"
      KindEdit -> "edit"
