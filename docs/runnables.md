# Runnables

The runnable layer is the `Runnable` interface of `langchain-core` 1.8.6: one unit of work that can be
invoked on one input, batched under a concurrency limit, streamed and transformed, that reports to the
callbacks of its run configuration, and that composes with sequences, parallel maps, lambdas,
generators, passthrough, branches, routers, retries, fallbacks, lifecycle listeners and message
history, plus the drawable graph of a composition and its Mermaid and ASCII exports. The umbrella
`LangChain.Core.Runnables` re-exports the call interface and the combinators; the modules are:

- `LangChain.Core.Runnables.Types`: the `Runnable` record, `ValueRunnable`, `BatchMode`, `BatchResult`
  and the `RunnablesError` failures.
- `LangChain.Core.Runnables.Base`: `invoke`, `batch`, `stream` and `transform`, the chain run of a call
  (`withChainRun`, `childConfig`), lambdas, generators, sequences, parallel maps, `runnableEach`,
  coercion, binding and the lifecycle listeners.
- `LangChain.Core.Runnables.Passthrough`, `.Branch`, `.Router`, `.Retry`, `.Fallbacks` and `.History`:
  the wrappers named after their Python classes.
- `LangChain.Core.Runnables.Graph.Types`, `.Graph.Mermaid` and `.Graph.Ascii`: the drawable graph and
  its exports.
- `LangChain.Core.Runnables.Iter`: the tee and the batching helpers of the stream path.
- `LangChain.Core.Runnables.Utils`: the chunk `+` (`addValues`, `AddChunks`) and two text helpers.
- `LangChain.Core.Runnables.Node`: `runnableCall`, the adapter a graph-engine node body calls.

The run configuration is the `RunnableConfig` of `LangChain.Core.Callbacks.Config`, and the callback
manager, the retry loop and the `Run` record are the ones of the callbacks and tracers layers; the
runnable layer does not redefine them.

## Calling a runnable

A `Runnable i o` is one record of `IO` functions. Every call reads the runnable, then the input, then
an optional configuration, which `ensureConfig` completes, so a call always sees tags, metadata,
callbacks, the recursion limit of `25` and no concurrency limit unless the caller sets one. A failure
is an exception and reaches the caller unchanged, so a retry or a fallback matches on the real
exception type.

```haskell
import LangChain.Core.Runnables

addOne :: Runnable Int Int
addOne = runnableLambda (\x _config -> pure (x + 1))

main :: IO ()
main = do
  print =<< invoke addOne 1 Nothing                                        -- 2
  print =<< batch addOne [1, 2, 3] (Just defaultRunnableConfig {rcMaxConcurrency = Just 2})
```

`batch` runs its inputs on threads, at most the maximum concurrency of the configuration at once,
and returns the outputs in input order; it raises the failure of the first failed input once every
input has run. `batchResults` keeps each failure at its position instead. A configuration is copied
for each input, and its run identifier applies to the first input only.

`stream` yields the output of one input as chunks; the default is one chunk. `transform` turns a
stream of inputs into a stream of outputs; the default adds the input chunks with `addChunks` (the
`AddableDict` `+` for JSON values) and streams the result. A generator overrides it and emits each
chunk before its input ends.

## Callbacks

Every combinator opens one chain run on the callback manager of its configuration, named after the
configuration's run name or the runnable, reports the output or the failure, and gives each nested
call a configuration whose callbacks are a child manager of that run. A sequence step gets the tag
`seq:step:<n>`, a parallel entry `map:key:<key>`, a branch condition `condition:<n>`, a branch body
`branch:<n>` or `branch:default`, and a retry attempt after the first `retry:attempt:<n>`; a tag is
given to the child only and is not inherited further. A run identifier in a configuration is the
identifier of the run that configuration starts.

## Combinators

Composition happens at `ValueRunnable = Runnable Value Value`; `toValue` converts a typed runnable,
parsing its input and encoding its output. `runnableSequence` takes a non-empty list of steps and
`<>` flattens two sequences into one; `sequenceToValue` runs them in order, batches each step over
all inputs and pipes the transform of each step into the next. `runnableParallel` runs its entries
concurrently on the same input and returns the map of their outputs; its stream emits one-key chunks
as each entry produces them. `runnableLambda` and `runnableLambdaResult` wrap a function, which may
return a further runnable (invoked with the recursion limit lowered by one) or the chunks of a
generator function. `runnableGenerator` wraps a stream function. `runnableEach` applies a runnable to
each element of a list through that runnable's own batch. `bind` and `withConfig` build a `Binding`
whose arguments and configuration are merged into every call, the later value winning.

`runnablePassthrough` returns its input and `passthroughTap` calls an `IO` side function first;
`runnableAssign` merges the output of a parallel map into a map input, the new keys winning; a pick
returns one key or the map of several. Both fail on an input that is not a map with
`The input to RunnablePassthrough.assign() must be a dict.` `runnableBranch` evaluates its conditions
in order and runs the body of the first that holds, or the default; `runnableBranchFrom` takes the
Python argument list and refuses fewer than two with `RunnableBranch requires at least two branches`.
`routerRunnable` selects a runnable by the `key` of a map input and fails on an unknown key with
`No runnable associated with key '<key>'`.

## Retry, fallbacks, listeners and history

`withRetry` retries a failing call under the `RetrySettings` of `LangChain.Core.Callbacks.Retry`: a
predicate on the exception, a maximum of attempts and an exponential wait. `withFallbacks` tries a
runnable then its fallbacks in order, moves on only for a handled failure, raises the first handled
failure when all fail, and with an exception key passes the last failure to the next attempt; its
stream moves to the next runnable when one fails before its first chunk. `withListeners` calls a
start, end and error listener once with the `Run` of the wrapped runnable, also inside a chain group.
`runnableWithMessageHistory` reads a conversation from a `MessageHistory` before the call and appends
the new input and output messages after a successful one; the store comes from a factory that
receives the `session_id` configurable value.

## The graph

`Graph`, `Node` and `Edge` follow `graph.py`: adding an identifier twice fails with
`Node with id <id> already exists`, `firstNode` and `lastNode` are the single node without an incoming
(or outgoing) edge, and the trims remove them only when another candidate exists. `drawMermaid`
follows `graph_mermaid.py` line for line, with the frontmatter, the node shapes, the escaping, the
subgraphs and the three `classDef` lines. `drawAscii` draws three-line boxes on a layered layout with
`*` edges and `.` conditional edges; it is written without `grandalf` and reproduces the Python
drawings of a chain.

## Not ported

The configurable fields and alternatives, the schema introspection, the PNG export, the async twins
and `as_tool` are not ported; the design of the change gives the reason for each.

---

[Documentation map](../README.md#documentation)
