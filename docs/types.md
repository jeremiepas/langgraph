# Types and run configuration

The core types and the run configuration of the graph engine live in five modules:

- `LangGraph.Types`: the core value types of a run, the stream modes, `Command`, `Send`, the state
  snapshot and the superstep tasks.
- `LangGraph.Types.Config`: the run configuration, with its merge, ensure and patch semantics, and
  its recursion limit, store and stream-writer access.
- `LangGraph.Retry`: the retry policy and the classification of a failure as retryable or not.
- `LangGraph.Cache.Key`: the cache policy and the key under which a node's output is cached.
- `LangGraph.Interrupt`: the interrupt that pauses a run and the value used to resume it.

## Stream modes

The mode of a stream selects which events reach the caller while the run executes. `values` emits
the state after each step, including interrupts; `updates` emits the node or task names and the
updates they return after each step; `checkpoints` emits an event when a checkpoint is created;
`tasks` emits events when tasks start and finish, with their results and errors; `debug` emits the
`checkpoints` and `tasks` events for debugging; `messages` emits LLM messages token-by-token with
metadata; `custom` emits custom data written with `StreamWriter` from inside nodes or tasks; and
`tools` emits events when tool calls start, stream partial output, finish or fail.

## Commands and sends

A `Command` redirects the run to a specific node: it carries the name of the node to run and the
value to pass to it, so a node's output can be aimed at the next node instead of following the graph's
normal edges. A `Send` is the same idea at the checkpoint layer: it pairs a node name with an
argument, and is the value stored in the `__pregel_tasks` channel so the runtime knows which nodes
to call in the next superstep. The node name and the argument of a `Command` match those of the
`Send` it is serialized to.

## Interrupts

An interrupt pauses a run at a node and hands a value to the caller, so a human or another system can
react. The interrupt value is written to the `__interrupt__` channel, and to resume the caller
provides a value, which is written to the `__resume__` channel; the run then continues from the
paused node with the value made available to it.

## Retry

A retry policy decides how often a node may be retried after it fails, and the failure classification
decides whether a given failure is retryable at all. The policy carries the maximum number of attempts
and the delay between attempts. When a node fails, the runtime classifies the failure; only a
retryable failure is retried, up to the maximum number of attempts, and a non-retryable failure or an
exhausted retry count stops the run.

## Cache policy and keys

A cache policy decides whether a node's output is cached and for how long. The cache key is derived
from the node's input only: the input is frozen into its canonical form and CBOR-encoded. The node
name is the namespace of the cache entry, so the same input under different nodes addresses
different entries, and the full key pairs the namespace with the cache key.

## Run configuration

The run configuration describes how a run is executed and is combined with the defaults by three
semantics: `merge` overlays the caller's values on the defaults so a missing key falls back to its
default, `ensure` fills a missing key with a default without overwriting a key that is present, and
`patch` applies a partial update that replaces only the keys it names. The configuration carries
tags, metadata and configurable values, the recursion limit (by default 10007, read from
`LANGGRAPH_DEFAULT_RECURSION_LIMIT`), the run name and identifier, the maximum concurrency, a
durability setting that controls when writes are persisted, the store, and the stream writer.

## State snapshot and tasks

The state snapshot is the graph's state at a point in the run, and the superstep tasks are the tasks
scheduled for the next step. The tasks are stored in the `__pregel_tasks` channel, and a snapshot
with its tasks describes where the run is and what it will do next, so a run can be resumed, replayed
or forked from a checkpoint that stores both.

---

[Documentation map](../README.md#documentation)
