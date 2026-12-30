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
-- body, and returns the compiled graph; a compiled builder accepts no change.
-- "LangGraph.Graph.Run" turns the compiled graph into a 'LangGraph.Pregel.Pregel'
-- graph and runs it.
module LangGraph.Graph.State
  ( NodeBody
  -- ^ The body of a node: it reads the state and returns a partial update.
  , TaskContext (..)
  -- ^ What a node body sees of its task: the run configuration and the @Send@ argument.
  , TaskOutput (..)
  -- ^ What a task body returns: the partial update and the routes it asks for.
  , Route (..)
  -- ^ A target a routing function or a task asks for: a node or a @Send@ to a node.
  , FanoutSpec (..)
  -- ^ A conditional edge whose routing function may return @Send@ routes.
  , StateNode (..)
  -- ^ A registered node: an optional body and its per-node policies.
  , stateNodeTask
  -- ^ A node whose body reads its task and may route.
  , addFanoutEdges
  -- ^ Add a conditional edge whose routes may be @Send@ packets.
  , graphFanouts
  -- ^ Read the fan-out edges as (source, edge) pairs in insertion order.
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
  , NodeInput (..)
  -- ^ The state fields a compiled node reads.
  , CompiledNode (..)
  -- ^ A node wired to its trigger channel, its writes and resolved policies.
  , CompiledBranch (..)
  -- ^ A conditional edge wired to its branch channel.
  , CompiledGraph (..)
  -- ^ The compiled, runnable form of a builder.
  , branchToChannel
  -- ^ The name of the @branch:to:<node>@ channel of a node.
  , branchChannel
  -- ^ The name of the branch channel of a conditional edge.
  , joinChannel
  -- ^ The name of the barrier channel of a join.
  , startChannel
  -- ^ The name of the start channel.
  , compileGraph
  -- ^ Validate and compile a builder.
  , compileBuilder
  -- ^ Compile a builder and mark it compiled.
  , isCompiled
  -- ^ Tell whether a builder has compiled.
  , NodeResult (..)
  -- ^ What a typed node body returns: an update, a command or a list of results.
  , WiredBody
  -- ^ A node body wired to the channels: it reads them and returns the new ones.
  , adaptNodeResult
  -- ^ Flatten a node result into partial updates and commands.
  , wireBody
  -- ^ Wire a typed body to the channels of a state spec.
  , wireEncodedBody
  -- ^ Wire a body that reads the state encoded as JSON.
  , wireStateNode
  -- ^ Wire the JSON body of a registered node.
  ) where

import Data.Aeson (Value (Null))
import Data.Maybe (isJust)
import LangGraph.Types (RunConfig)
import LangGraph.Types.Config (defaultRunConfig)
import Data.Text (Text)
import qualified Data.Text as Text
import LangGraph.Channels.Declare (StateSpec, assembleState, stepChannels)
import LangGraph.Errors (LangGraphError)
import qualified LangGraph.Errors as Errors
import LangGraph.Graph.Schema
  ( FieldInfo (..)
  , GraphSchema
  , schemaChannels
  , schemaDecodeUpdate
  , schemaEncodeState
  )
import LangGraph.Types (CachePolicy, Command (..), GraphError, RetryPolicy, TimeoutPolicy)

-- | The body of a node: it reads the state and returns a partial update as JSON.
type NodeBody s = s -> IO Value

-- | What a node body sees of the task it runs in: the run configuration, which
--   carries the runtime ('LangGraph.Runtime.runtimeFromConfig'), and the
--   argument of the @Send@ that made the task, absent for a task a channel
--   triggered.
data TaskContext = TaskContext
  { -- | The configuration of the run, holding the runtime.
    taskConfig :: RunConfig
  , -- | The argument of the @Send@ of this task.
    taskSend :: Maybe Value
  }

-- | A target asked for by a routing function or a task.
data Route
  = -- | Run a node, or end the run for @__end__@, in the next step.
    RouteTo Text
  | -- | Run a node in the next step with this argument, as a @Send@.
    RouteSend Text Value
  deriving stock (Eq, Show)

-- | What a task body returns: the partial update as JSON, written to the
--   state, and the routes it asks for, taken as well as the edges leaving the
--   node (the @goto@ of a command).
data TaskOutput = TaskOutput
  { -- | The partial update; @null@ writes nothing.
    outUpdate :: Value
  , -- | The routes asked for by the task.
    outRoutes :: [Route]
  }

-- | A conditional edge whose routing function returns routes, so that it may
--   send one task per item with its own argument. It cannot have a path map.
data FanoutSpec s = FanoutSpec
  { -- | The name of the edge, unique on its source with the branch names.
    fanoutName :: Text
  , -- | The routing function.
    fanoutRoute :: s -> IO [Route]
  }

-- | A registered node: an optional body and its per-node policies.
data StateNode s = StateNode
  { -- | The body of the node, absent until it is set.
    nodeBody :: Maybe (NodeBody s)
  , -- | The body that reads its task and may route; when present a run uses it
    --   in place of 'nodeBody'.
    nodeTaskBody :: Maybe (TaskContext -> s -> IO TaskOutput)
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
  , sgFanouts :: [(Text, FanoutSpec s)]
  , sgCompiled :: Bool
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
  | -- | The builder has compiled and accepts no more change.
    AlreadyCompiled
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
  show AlreadyCompiled = "The graph is already compiled; the builder accepts no more change."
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
stateNode body = StateNode (Just body) Nothing Nothing Nothing Nothing

-- | A node whose body reads its task (the run configuration and the @Send@
--   argument) and returns an update with the routes it asks for. It has no
--   policy. Run without a graph, its 'nodeBody' reads the default
--   configuration and ignores the routes.
stateNodeTask :: (TaskContext -> s -> IO TaskOutput) -> StateNode s
stateNodeTask body =
  StateNode
    { nodeBody = Just (fmap outUpdate . body (TaskContext defaultRunConfig Nothing))
    , nodeTaskBody = Just body
    , nodeRetry = Nothing
    , nodeCache = Nothing
    , nodeTimeout = Nothing
    }

-- | A node with no body and no policy.
deferredNode :: StateNode s
deferredNode = StateNode Nothing Nothing Nothing Nothing Nothing

-- | Create a builder from a schema: no node and no default policy.
newStateGraph :: GraphSchema s u c -> StateGraph s u c
newStateGraph schema = StateGraph schema [] noDefaults [] [] [] [] False

-- | Set the builder defaults; they are applied to every node that leaves a
--   policy unset when the graph is compiled.
setNodeDefaults :: NodeDefaults -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setNodeDefaults d g = do
  checkOpen g
  pure g {sgDefaults = d}

-- | Refuse a change to a builder that has compiled.
checkOpen :: StateGraph s u c -> Either StateGraphError ()
checkOpen g = if sgCompiled g then Left AlreadyCompiled else Right ()

-- | Tell whether a builder has compiled; it then refuses every change.
isCompiled :: StateGraph s u c -> Bool
isCompiled = sgCompiled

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
  checkOpen g
  checkName name g
  pure g {sgNodes = sgNodes g ++ [(name, node)]}

-- | Register a node whose body is set later with 'setNode'; the policies of
--   the given node are kept and its body is dropped. Compile refuses the
--   graph while the body is missing.
addDeferredNode :: Text -> StateNode s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addDeferredNode name node = addNode name node {nodeBody = Nothing, nodeTaskBody = Nothing}

-- | Set the body of a registered node, failing when the node is unknown.
setNode :: Text -> NodeBody s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
setNode name body g
  | sgCompiled g = Left AlreadyCompiled
  | isJust (lookup name (sgNodes g)) =
      pure g {sgNodes = [(n, if n == name then x {nodeBody = Just body, nodeTaskBody = Nothing} else x) | (n, x) <- sgNodes g]}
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
  checkOpen g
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
  checkOpen g
  if source == endNode then Left EdgeFromEnd else Right ()
  if source == startNode || isJust (lookup source (sgNodes g)) then Right () else Left (UnknownNode source)
  checkBranchName source (branchName b) g
  pure g {sgBranches = sgBranches g ++ [(source, b)]}

-- | Refuse a branch name already used on a source by a branch or a fan-out edge.
checkBranchName :: Text -> Text -> StateGraph s u c -> Either StateGraphError ()
checkBranchName source name g
  | any (\(s, x) -> s == source && branchName x == name) (sgBranches g)
      || any (\(s, x) -> s == source && fanoutName x == name) (sgFanouts g) =
      Left (DuplicateBranch name source)
  | otherwise = Right ()

-- | Add a conditional edge whose routing function returns routes, so that it
--   can send one task per item, each with its own argument (the @v2@ tool
--   route). The source rules and the unique name are those of
--   'addConditionalEdges'; a routed node that does not exist fails the run.
addFanoutEdges :: Text -> FanoutSpec s -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addFanoutEdges source f g = do
  checkOpen g
  if source == endNode then Left EdgeFromEnd else Right ()
  if source == startNode || isJust (lookup source (sgNodes g)) then Right () else Left (UnknownNode source)
  checkBranchName source (fanoutName f) g
  pure g {sgFanouts = sgFanouts g ++ [(source, f)]}

-- | Read the fan-out edges as (source, edge) pairs in insertion order.
graphFanouts :: StateGraph s u c -> [(Text, FanoutSpec s)]
graphFanouts = sgFanouts

-- | Add a sequence of nodes in order, with an edge from each node to the next
--   and no edge from @__start__@. An empty sequence is refused, and a name that
--   repeats or is already registered is refused naming the node. The builder
--   is unchanged when the call fails.
addSequence :: [(Text, StateNode s)] -> StateGraph s u c -> Either StateGraphError (StateGraph s u c)
addSequence [] _ = Left EmptySequence
addSequence nodes g = do
  checkOpen g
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
--   interrupt lists. It refuses, in this order: an edge or join whose source or
--   target is unknown, or a branch whose source is unknown (naming it; the
--   targets of a branch with no path map are not known before the run), a
--   graph with no edge, join or
--   branch leaving @__start__@, a path map naming an unknown target, an
--   interrupt on an unknown node (naming it) and a node without a body.
validateGraph :: [Text] -> StateGraph s u c -> Either StateGraphError ()
validateGraph interrupts g = do
  mapM_ (\(s, t) -> endpoints [s] t) (sgEdges g)
  mapM_ (uncurry endpoints) (sgJoins g)
  mapM_ (\(s, _) -> endpoints [s] endNode) (sgBranches g)
  mapM_ (\(s, _) -> endpoints [s] endNode) (sgFanouts g)
  if startNode `elem` sources then Right () else Left MissingEntryPoint
  checkBranchTargets g
  mapM_ (\n -> if isJust (lookup n (sgNodes g)) then Right () else Left (UnknownInterruptNode n)) interrupts
  checkNodeBodies g
  where
    sources =
      map fst (sgEdges g) ++ concatMap fst (sgJoins g) ++ map fst (sgBranches g) ++ map fst (sgFanouts g)
    endpoints ss t = do
      mapM_ (\n -> known n startNode) ss
      known t endNode
    known n special
      | n == special || isJust (lookup n (sgNodes g)) = Right ()
      | otherwise = Left (UnknownNode n)

-- | The state fields a compiled node reads: the channel fields of the state
--   schema, in order.
newtype NodeInput = NodeInput
  { -- | The names of the fields the node receives.
    inputFields :: [Text]
  }
  deriving stock (Eq, Show)

-- | A node wired for the run: it is triggered by its @branch:to:<node>@
--   channel (and by the barrier channel of every join that targets it), it
--   writes the @branch:to:<target>@ channel of every plain edge leaving it and
--   the barrier channel of every join it belongs to, and it carries the
--   policies resolved against the builder defaults.
data CompiledNode s = CompiledNode
  { -- | The channels that trigger the node.
    cnTriggers :: [Text]
  , -- | The channels the node writes when it completes.
    cnWrites :: [Text]
  , -- | What the node reads from the state.
    cnInput :: NodeInput
  , -- | The node with its policies resolved.
    cnNode :: StateNode s
  }

-- | A conditional edge wired for the run: its source, its branch channel and
--   the @branch:to:<target>@ channels it may write (all node channels when
--   there is no path map).
data CompiledBranch s = CompiledBranch
  { -- | The source of the branch.
    cbSource :: Text
  , -- | The branch channel.
    cbChannel :: Text
  , -- | The channels a route may write; absent without a path map.
    cbTargets :: Maybe [Text]
  , -- | The branch specification.
    cbSpec :: BranchSpec s
  }

-- | A compiled graph: the schema, the start channel and its writes, the
--   nodes, one branch channel for each conditional edge and one barrier
--   channel for each join.
data CompiledGraph s u c = CompiledGraph
  { -- | The state, input, output and context schemas.
    cgSchema :: GraphSchema s u c
  , -- | The start channel.
    cgStartChannel :: Text
  , -- | The channels written by the edges leaving @__start__@.
    cgStartWrites :: [Text]
  , -- | The compiled nodes in registration order.
    cgNodes :: [(Text, CompiledNode s)]
  , -- | The compiled conditional edges.
    cgBranches :: [CompiledBranch s]
  , -- | The fan-out edges, with their sources.
    cgFanouts :: [(Text, FanoutSpec s)]
  , -- | The barrier channels, one per join, with the sources each waits for.
    cgBarriers :: [(Text, [Text])]
  }

-- | The name of the channel that triggers a node.
branchToChannel :: Text -> Text
branchToChannel n = "branch:to:" <> n

-- | The name of the branch channel of a conditional edge on a source.
branchChannel :: Text -> Text -> Text
branchChannel source name = "branch:" <> source <> ":" <> name

-- | The name of the barrier channel of a join.
joinChannel :: [Text] -> Text -> Text
joinChannel sources target = "join:" <> Text.intercalate "+" sources <> ":" <> target

-- | The name of the start channel.
startChannel :: Text
startChannel = startNode

-- | Validate a builder (see 'validateGraph') and compile it. The interrupt
--   lists are checked against the nodes. Plain edges write the target's
--   trigger channel, joins write a barrier channel that also triggers the
--   target, and builder defaults fill only the policies a node leaves unset.
compileGraph :: [Text] -> StateGraph s u c -> Either StateGraphError (CompiledGraph s u c)
compileGraph interrupts g = do
  validateGraph interrupts g
  pure
    CompiledGraph
      { cgSchema = sgSchema g
      , cgStartChannel = startChannel
      , cgStartWrites = edgeWrites startNode
      , cgNodes = [(n, wire n x) | (n, x) <- resolvedNodes g]
      , cgBranches =
          [ CompiledBranch s (branchChannel s (branchName b)) (targets b) b
          | (s, b) <- sgBranches g
          ]
      , cgFanouts = sgFanouts g
      , cgBarriers = [(joinChannel ss t, ss) | (ss, t) <- sgJoins g]
      }
  where
    input = NodeInput (map infoName (schemaChannels (sgSchema g)))
    edgeWrites src = [branchToChannel t | (s, t) <- sgEdges g, s == src, t /= endNode]
    wire n x =
      CompiledNode
        { cnTriggers =
            branchToChannel n : [joinChannel ss t | (ss, t) <- sgJoins g, t == n]
        , cnWrites = edgeWrites n ++ [joinChannel ss t | (ss, t) <- sgJoins g, n `elem` ss]
        , cnInput = input
        , cnNode = x
        }
    targets b = case branchPathMap b of
      Nothing -> Nothing
      Just (PathMap m) -> Just [branchToChannel t | (_, t) <- m, t /= endNode]

-- | Compile a builder like 'compileGraph' and return it marked compiled. The
--   marked builder refuses every later node, edge, branch, sequence or setter
--   call with 'AlreadyCompiled', so the compiled graph stays as it was.
compileBuilder :: [Text] -> StateGraph s u c -> Either StateGraphError (CompiledGraph s u c, StateGraph s u c)
compileBuilder interrupts g = do
  cg <- compileGraph interrupts g
  pure (cg, g {sgCompiled = True})

-- | What a typed node body returns: a partial update, a command (whose update
--   is a JSON partial update) or a list of results applied in order.
data NodeResult u
  = -- | A partial update record.
    NodeUpdate u
  | -- | A command: its update is applied and its goto and resume are kept.
    NodeCommand Command
  | -- | Several results, applied in order.
    NodeResults [NodeResult u]

-- | A node body wired to the channels: it reads the channels of a state spec,
--   runs, and returns the state spec with the node's writes applied and the
--   commands to route, with their update already applied.
type WiredBody s u = StateSpec s u -> IO (Either LangGraphError (StateSpec s u, [Command]))

-- | Flatten a node result into the partial updates to write, in order, and
--   the commands, whose update is decoded with the schema and removed from the
--   command that is returned.
adaptNodeResult :: GraphSchema s u c -> NodeResult u -> Either GraphError ([u], [Command])
adaptNodeResult _ (NodeUpdate u) = Right ([u], [])
adaptNodeResult schema (NodeCommand cmd) = case commandUpdate cmd of
  Nothing -> Right ([], [cmd])
  Just v -> do
    u <- schemaDecodeUpdate schema v
    Right ([u], [cmd {commandUpdate = Nothing}])
adaptNodeResult schema (NodeResults rs) = do
  parts <- mapM (adaptNodeResult schema) rs
  Right (concatMap fst parts, concatMap snd parts)

-- | Run a body on the state assembled from the channels, then write its result
--   to the channels with 'stepChannels'.
runWired :: GraphSchema s u c -> (s -> IO (NodeResult u)) -> WiredBody s u
runWired schema body spec = do
  result <- body (assembleState spec)
  pure $ case adaptNodeResult schema result of
    Left e -> Left (Errors.GraphError e)
    Right (updates, cmds) -> do
      spec' <- foldl (\acc u -> acc >>= fmap fst . flip stepChannels u) (Right spec) updates
      Right (spec', cmds)

-- | Wire a typed body: it receives the state assembled from the channels and
--   its update is written with 'stepChannels'.
wireBody :: GraphSchema s u c -> (s -> IO (NodeResult u)) -> WiredBody s u
wireBody = runWired

-- | Wire a body that reads the state encoded as JSON with the schema's state
--   codec.
wireEncodedBody :: GraphSchema s u c -> (Value -> IO (NodeResult u)) -> WiredBody s u
wireEncodedBody schema body = runWired schema (body . schemaEncodeState schema)

-- | Wire the JSON body of a registered node: its result is decoded as a partial
--   update, and @null@ writes nothing. Absent when the node has no body.
wireStateNode :: GraphSchema s u c -> StateNode s -> Maybe (WiredBody s u)
wireStateNode schema node = fmap wire (nodeBody node)
  where
    wire body spec = do
      v <- body (assembleState spec)
      case v of
        Null -> pure (Right (spec, []))
        _ -> case schemaDecodeUpdate schema v of
          Left e -> pure (Left (Errors.GraphError e))
          Right u -> runWired schema (const (pure (NodeUpdate u))) spec
