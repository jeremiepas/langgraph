-- Copyright (c) 2024 LangChain, Inc.
-- Adapted from LangGraph <https://github.com/langchain-ai/langgraph>, commit 3e3dbd4.
-- Licensed under the MIT License; see LICENSE.
--
-- | The state graph builder and its compile step.
--
-- A node is registered by name with a body and optional policies; the name
-- must be unique and must not be @__start__@, @__end__@ or contain @|@ or @:@.
-- Edges link one source to one target, joins wait for several sources, and
-- conditional edges route with a function and an optional path map. An edge
-- cannot leave @__end__@ or enter @__start__@, and an unknown source or
-- target is refused at the call. Compile refuses a graph with no entry point,
-- an unknown endpoint, an interrupt on an unknown node or a node without a
-- body, and returns a runnable graph; a compiled builder accepts no change.
--
-- The API is defined by the @a2a-langgraph-state-graph@ change; the task steps fill it.
module LangGraph.Graph.State
  ( NodeBody
  -- ^ The body of a node: it reads the state and returns a partial update.
  , StateNode (..)
  -- ^ A registered node: an optional body and its per-node policies.
  , NodeDefaults (..)
  -- ^ The builder-wide policies applied to nodes that leave one unset.
  , StateGraph
  -- ^ The state graph builder.
  , StateGraphError (..)
  -- ^ A refused builder call or compile.
  , startNode
  -- ^ The reserved name of the entry node, @__start__@.
  , endNode
  -- ^ The reserved name of the exit node, @__end__@.
  , noDefaults
  -- ^ Builder defaults that set no policy.
  , stateNode
  -- ^ A node with a body and no policy.
  , deferredNode
  -- ^ A node with no body and no policy.
  , newStateGraph
  -- ^ Create a builder from a schema.
  , setNodeDefaults
  -- ^ Set the builder defaults applied at compile.
  , addNode
  -- ^ Register a node with a body.
  , addDeferredNode
  -- ^ Register a node whose body is set later.
  , setNode
  -- ^ Set the body of a registered node.
  , graphSchema
  -- ^ Read the schema of a builder.
  , graphDefaults
  -- ^ Read the defaults of a builder.
  , graphNodes
  -- ^ Read the registered nodes in registration order.
  , resolvedNodes
  -- ^ Read the nodes with the builder defaults applied to unset policies.
  , checkNodeBodies
  -- ^ Refuse a builder with a node that still has no body.
  , addEdge
  -- ^ Add a directed edge from one source to one target.
  , addJoin
  -- ^ Add one barrier edge from several sources to one target.
  , graphEdges
  -- ^ Read the plain edges in insertion order.
  , graphJoins
  -- ^ Read the joins in insertion order.
  , RouteKey
  -- ^ A key returned by a routing function.
  , PathMap (..)
  -- ^ The translation from route keys to node names.
  , BranchSpec (..)
  -- ^ A conditional edge: a name, a routing function and an optional path map.
  , runBranch
  -- ^ Run a branch on a state and translate its route keys to targets.
  , addConditionalEdges
  -- ^ Add a conditional edge from a source node.
  , graphBranches
  -- ^ Read the branches as (source, branch) pairs in insertion order.
  , checkBranchTargets
  -- ^ Refuse a branch whose path map names an unknown target.
  , addSequence
  -- ^ Add nodes in order and an edge from each node to the next.
  , setEntryPoint
  -- ^ Add an edge from @__start__@ to a node.
  , setConditionalEntryPoint
  -- ^ Add a conditional edge from @__start__@.
  , setFinishPoint
  -- ^ Add an edge from a node to @__end__@.
  , validateGraph
  -- ^ Validate a builder and the interrupt node names before compile.
  ) where

import Data.Aeson (Value)
import Data.Maybe (isJust)
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Graph.Schema (GraphSchema)
import LangGraph.Types (CachePolicy, RetryPolicy, TimeoutPolicy)

-- | The body of a node: it reads the state and returns a partial update as JSON.
type NodeBody s = s -> IO Value

-- | A registered node: an optional body and its per-node policies.
data StateNode s = StateNode
  { -- | The body of the node, absent until it is set.
    nodeBody :: Maybe (NodeBody s)
  , -- | The retry policy of the node, or the builder default when absent.
    nodeRetry :: Maybe RetryPolicy
  , -- | The cache policy of the node, or the builder default when absent.
    nodeCache :: Maybe CachePolicy
  , -- | The timeout policy of the node, or the builder default when absent.
    nodeTimeout :: Maybe TimeoutPolicy
  }

-- | The builder-wide policies applied to nodes that leave one unset.
data NodeDefaults = NodeDefaults
  { -- | The default retry policy.
    defaultRetry :: Maybe RetryPolicy
  , -- | The default cache policy.
    defaultCache :: Maybe CachePolicy
  , -- | The default timeout policy.
    defaultTimeout :: Maybe TimeoutPolicy
  }

-- | The state graph builder: a schema, the nodes in registration order and
--   the node defaults.
data StateGraph s u c = StateGraph
  { sgSchema :: GraphSchema s u c
  , sgNodes :: [(Text, StateNode s)]
  , sgDefaults :: NodeDefaults
  , sgEdges :: [(Text, Text)]
  , sgJoins :: [([Text], Text)]
  , sgBranches :: [(Text, BranchSpec s)]
  }

-- | A key returned by a routing function.
type RouteKey = Text

-- | The translation from route keys to node names or @__end__@, in order.
newtype PathMap = PathMap [(RouteKey, Text)]
  deriving stock (Eq, Show)

-- | A conditional edge: its name, the routing function (one key or a list of
--   keys) and an optional path map. Without a path map a key is itself a
--   node name or @__end__@.
data BranchSpec s = BranchSpec
  { -- | The branch name, unique on its source.
    branchName :: Text
  , -- | The routing function, returning the route keys.
    branchRoute :: s -> IO [RouteKey]
  , -- | The optional path map.
    branchPathMap :: Maybe PathMap
  }

-- | A refused builder call or compile; each error names the node.
data StateGraphError
  = -- | A node with this name is already registered.
    DuplicateNode Text
  | -- | The name is @__start__@ or @__end__@.
    ReservedNodeName Text
  | -- | The name holds a reserved character, given second.
    ReservedNodeCharacter Text Char
  | -- | No node has this name.
    UnknownNode Text
  | -- | Compile found a node with no body.
    NodeWithoutBody Text
  | -- | An edge cannot start at @__end__@.
    EdgeFromEnd
  | -- | An edge cannot end at @__start__@.
    EdgeToStart
  | -- | A join was given no source.
    JoinWithoutSource
  | -- | A branch with this name already leaves this source (branch, source).
    DuplicateBranch Text Text
  | -- | A route key has no entry in the path map.
    UnknownRouteKey Text
  | -- | A path map names an unknown target (source, branch, target).
    UnknownBranchTarget Text Text Text
  | -- | A sequence was given no node.
    EmptySequence
  | -- | No edge, join or branch leaves @__start__@.
    MissingEntryPoint
  | -- | An interrupt names a node that does not exist.
    UnknownInterruptNode Text
  deriving stock (Eq)

-- | Show the message of a builder error, naming the node and the reason.
instance Show StateGraphError where
  show (DuplicateNode n) = "Node `" ++ Text.unpack n ++ "` already present."
  show (ReservedNodeName n) = "Node `" ++ Text.unpack n ++ "` is reserved."
  show (ReservedNodeCharacter n c) =
    "Node `" ++ Text.unpack n ++ "`: '" ++ [c] ++ "' is a reserved character and is not allowed in node names."
  show (UnknownNode n) = "Found no node named `" ++ Text.unpack n ++ "`."
  show (NodeWithoutBody n) = "Node `" ++ Text.unpack n ++ "` has no body; set one with setNode before compile."
  show EdgeFromEnd = "Edge cannot start at `__end__`."
  show EdgeToStart = "Edge cannot end at `__start__`."
  show JoinWithoutSource = "A join needs at least one source."
  show (DuplicateBranch b s) =
    "Branch with name `" ++ Text.unpack b ++ "` already exists for node `" ++ Text.unpack s ++ "`."
  show (UnknownRouteKey k) = "Route key `" ++ Text.unpack k ++ "` is not in the path map."
  show EmptySequence = "Sequence requires at least one node."
  show MissingEntryPoint = "Graph must have an entry point: add an edge from `__start__`."
  show (UnknownInterruptNode n) = "Interrupt node `" ++ Text.unpack n ++ "` not found."
  show (UnknownBranchTarget s b t) =
    "At '" ++ Text.unpack s ++ "' node, branch `" ++ Text.unpack b ++ "` maps to unknown target `"
      ++ Text.unpack t
      ++ "`."

-- | The reserved name of the entry node.
startNode :: Text
startNode = "__start__"

-- | The reserved name of the exit node.
endNode :: Text
endNode = "__end__"

-- | Builder defaults that set no policy.
noDefaults :: NodeDefaults
noDefaults = NodeDefaults Nothing Nothing Nothing

-- | A node with a body and no policy.
stateNode :: NodeBody s -> StateNode s
stateNode body = StateNode (Just body) Nothing Nothing Nothing

-- | A node with no body and no policy.
deferredNode :: StateNode s
deferredNode = StateNode Nothing Nothing Nothing Nothing

-- | Create a builder from a schema: no node and no default policy.
newStateGraph :: GraphSchema s u c -> StateGraph s u c
newStateGraph schema = StateGraph schema [] noDefaults [] [] []

-- | Set the builder defaults; they are applied to every node that leaves a
--   policy unset when the graph is compiled.
setNodeDefaults :: NodeDefaults -> StateGraph s u c -> StateGraph s u c
setNodeDefaults d g = g {sgDefaults = d}

-- | Check a node name against the reserved names and characters and the
--   registered nodes.
checkName :: Text -> StateGraph s u c -> Either StateGraphError ()
checkName name g
  | name `elem` [startNode, endNode] = Left (ReservedNodeName name)
  | Just c <- Text.find (`elem` ['|', ':']) name = Left (ReservedNodeCharacter name c)
  | isJust (lookup name (sgNodes g)) = Left (DuplicateNode name)
  | otherwise = Right ()

-- | Register a node under a unique name. The name must not be @__start__@ or
--   @__end__@ and must not contain @|@ or @:@. The given node is kept as is;
--   use 'addDeferredNode' to register without a body.
addNode :: Text -> StateNode s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addNode name node g = do
  checkName name g
  pure g {sgNodes = sgNodes g ++ [(name, node)]}

-- | Register a node whose body is set later with 'setNode'; the policies of
--   the given node are kept and its body is dropped. Compile refuses the
--   graph while the body is missing.
addDeferredNode :: Text -> StateNode s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addDeferredNode name node = addNode name node {nodeBody = Nothing}

-- | Set the body of a registered node, failing when the node is unknown.
setNode :: Text -> NodeBody s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setNode name body g
  | isJust (lookup name (sgNodes g)) =
      pure g {sgNodes = [(n, if n == name then x {nodeBody = Just body} else x) | (n, x) <- sgNodes g]}
  | otherwise = Left (UnknownNode name)

-- | Read the schema of a builder.
graphSchema :: StateGraph s u c -> GraphSchema s u c
graphSchema = sgSchema

-- | Read the defaults of a builder.
graphDefaults :: StateGraph s u c -> NodeDefaults
graphDefaults = sgDefaults

-- | Read the registered nodes in registration order.
graphNodes :: StateGraph s u c -> [(Text, StateNode s)]
graphNodes = sgNodes

-- | Read the nodes with the builder defaults applied to every unset policy;
--   a policy set on a node wins over the default.
resolvedNodes :: StateGraph s u c -> [(Text, StateNode s)]
resolvedNodes g = [(n, resolve x) | (n, x) <- sgNodes g]
  where
    d = sgDefaults g
    resolve x =
      x
        { nodeRetry = maybe (defaultRetry d) Just (nodeRetry x)
        , nodeCache = maybe (defaultCache d) Just (nodeCache x)
        , nodeTimeout = maybe (defaultTimeout d) Just (nodeTimeout x)
        }

-- | Check one edge endpoint pair: the source must not be @__end__@, the target
--   must not be @__start__@, the source must be @__start__@ or registered, and
--   the target must be @__end__@ or registered.
checkEndpoints :: [Text] -> Text -> StateGraph s u c -> Either StateGraphError ()
checkEndpoints sources target g = do
  mapM_ (\s -> if s == endNode then Left EdgeFromEnd else Right ()) sources
  if target == startNode then Left EdgeToStart else Right ()
  mapM_ (\s -> known s startNode) sources
  known target endNode
  where
    known n special
      | n == special || isJust (lookup n (sgNodes g)) = Right ()
      | otherwise = Left (UnknownNode n)

-- | Add a directed edge. It is refused at the call when the source is
--   @__end__@, the target is @__start__@, or an endpoint is not registered
--   (the source may be @__start__@ and the target may be @__end__@). Several
--   edges leaving one source are all taken.
addEdge :: Text -> Text -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addEdge source target g = do
  checkEndpoints [source] target g
  pure g {sgEdges = sgEdges g ++ [(source, target)]}

-- | Add a join: the target runs once, after every source has completed. The
--   join is recorded as one barrier over all its sources and is refused under
--   the same endpoint rules as 'addEdge'; it needs at least one source.
addJoin :: [Text] -> Text -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addJoin [] _ _ = Left JoinWithoutSource
addJoin sources target g = do
  checkEndpoints sources target g
  pure g {sgJoins = sgJoins g ++ [(sources, target)]}

-- | Read the plain edges as (source, target) pairs in insertion order.
graphEdges :: StateGraph s u c -> [(Text, Text)]
graphEdges = sgEdges

-- | Read the joins as (sources, target) pairs in insertion order.
graphJoins :: StateGraph s u c -> [([Text], Text)]
graphJoins = sgJoins

-- | Run a branch on a state: call the routing function and translate every
--   key through the path map, or keep it as is without a path map. A key
--   missing from the path map is an error.
runBranch :: BranchSpec s -> s -> IO (Either StateGraphError [Text])
runBranch b st = mapM one <$> branchRoute b st
  where
    one k = case branchPathMap b of
      Nothing -> Right k
      Just (PathMap m) -> maybe (Left (UnknownRouteKey k)) Right (lookup k m)

-- | Add a conditional edge from a source node (or @__start__@). The branch
--   name must be unique on its source; the targets of a path map are checked
--   at compile with 'checkBranchTargets'.
addConditionalEdges :: Text -> BranchSpec s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addConditionalEdges source b g = do
  if source == endNode then Left EdgeFromEnd else Right ()
  if source == startNode || isJust (lookup source (sgNodes g)) then Right () else Left (UnknownNode source)
  if any (\(s, x) -> s == source && branchName x == branchName b) (sgBranches g)
    then Left (DuplicateBranch (branchName b) source)
    else Right ()
  pure g {sgBranches = sgBranches g ++ [(source, b)]}

-- | Add a sequence of nodes in order, with an edge from each node to the next
--   and no edge from @__start__@. An empty sequence is refused, and a name that
--   repeats or is already registered is refused naming the node. The builder
--   is unchanged when the call fails.
addSequence :: [(Text, StateNode s)] -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addSequence [] _ = Left EmptySequence
addSequence nodes g = do
  g' <- foldl (\acc (n, x) -> acc >>= addNode n x) (Right g) nodes
  let names = map fst nodes
  foldl (\acc (a, b) -> acc >>= addEdge a b) (Right g') (zip names (drop 1 names))

-- | Set the entry point: the same as an edge from @__start__@ to the node.
setEntryPoint :: Text -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setEntryPoint = addEdge startNode

-- | Set a conditional entry point: the same as a conditional edge from
--   @__start__@.
setConditionalEntryPoint :: BranchSpec s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setConditionalEntryPoint = addConditionalEdges startNode

-- | Set a finish point: the same as an edge from the node to @__end__@.
setFinishPoint :: Text -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setFinishPoint node = addEdge node endNode

-- | Read the branches as (source, branch) pairs in insertion order.
graphBranches :: StateGraph s u c -> [(Text, BranchSpec s)]
graphBranches = sgBranches

-- | Refuse a branch whose path map names a target that is neither a
--   registered node nor @__end__@, naming the source, branch and target.
--   Compile runs this check.
checkBranchTargets :: StateGraph s u c -> Either StateGraphError ()
checkBranchTargets g = mapM_ check (sgBranches g)
  where
    check (src, b) = case branchPathMap b of
      Nothing -> Right ()
      Just (PathMap m) ->
        mapM_
          ( \(_, t) ->
              if t == endNode || isJust (lookup t (sgNodes g))
                then Right ()
                else Left (UnknownBranchTarget src (branchName b) t)
          )
          m

-- | Refuse a builder with a node that still has no body, naming the first.
--   Compile runs this check.
checkNodeBodies :: StateGraph s u c -> Either StateGraphError ()
checkNodeBodies g = mapM_ check (sgNodes g)
  where
    check (n, x) = maybe (Left (NodeWithoutBody n)) (const (Right ())) (nodeBody x)

-- | Validate a builder before compile, given the nodes named by the
--   interrupt lists. It refuses, in this order: an edge, join or branch whose
--   source or target is unknown (naming it), a graph with no edge, join or
--   branch leaving @__start__@, a path map naming an unknown target, an
--   interrupt on an unknown node (naming it) and a node without a body.
validateGraph :: [Text] -> StateGraph s u c -> Either StateGraphError ()
validateGraph interrupts g = do
  mapM_ (\(s, t) -> endpoints [s] t) (sgEdges g)
  mapM_ (uncurry endpoints) (sgJoins g)
  mapM_ (\(s, _) -> endpoints [s] endNode) (sgBranches g)
  if startNode `elem` sources then Right () else Left MissingEntryPoint
  checkBranchTargets g
  mapM_ (\n -> if isJust (lookup n (sgNodes g)) then Right () else Left (UnknownInterruptNode n)) interrupts
  checkNodeBodies g
  where
    sources = map fst (sgEdges g) ++ concatMap fst (sgJoins g) ++ map fst (sgBranches g)
    endpoints ss t = do
      mapM_ (\n -> known n startNode) ss
      known t endNode
    known n special
      | n == special || isJust (lookup n (sgNodes g)) = Right ()
      | otherwise = Left (UnknownNode n)
