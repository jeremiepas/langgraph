# Nodes, branches and the functional API

A node is a function from its input and the run configuration to an `IO` result, not a framework
`Runnable` object. The layer is a port of `langgraph/pregel/_read.py`, `_write.py` and `_call.py`,
`langgraph/graph/_branch.py`, `langgraph/func/__init__.py` and `langgraph/_internal/_timeout.py`. It
lives in eight modules:

- `LangGraph.Pregel.Node`: `NodeBody`, `NodeResult`, `NodeChannels` and the `Node` record.
- `LangGraph.Pregel.Read`: `ChannelRead` and `readChannel`.
- `LangGraph.Pregel.Write`: the writer entries, `assembleWrites` and `doWrite`.
- `LangGraph.Pregel.Call`: the task, its future and the injected `Call`.
- `LangGraph.Pregel.Timeout`: `TimeoutValue` and `coerceTimeoutPolicy`.
- `LangGraph.Graph.Branch`: the conditional edge, its path map and `runBranch`.
- `LangGraph.Func`: `newEntrypoint` and the entrypoint's `Final` result.
- `LangGraph.Pregel`: the umbrella that re-exports the five `LangGraph.Pregel.*` modules above;
  `LangGraph.Graph.Branch` and `LangGraph.Func` are imported on their own.

## Nodes

A `Node` declares the channels it reads, the channels that trigger it, an optional input mapper, its
writers, its retry policies, its cache policy, its timeout policy, its tags and metadata, an optional
error-handler node and the subgraphs it calls directly. A node that reads one channel receives that
channel's value; a node that reads several receives a map from channel name to value, and the mapper
sees that assembled input before the body runs. The body receives the run configuration as an
argument; no ambient process-wide context is read.

A node runs in the next step when a channel in its trigger list is written. A channel that is read
but not listed as a trigger is available to the node without scheduling it, and a node whose trigger
channels are all empty does not run.

A body returns a state update, a `Command`, or a list that mixes both. A list is applied in order,
each element contributing its writes, and is never written as one opaque value; a command applies its
update and routes to its goto target in the same step.

## Reading and writing channels

`readChannel` reads one channel or a list of channels from the current state. One channel gives its
value and a list gives a map from channel name to value. It takes an optional mapper and a fresh flag
that reads the values written in the current step instead of the previous checkpoint. With no read
function configured it fails with an error that says the graph has no read function, and never
returns an empty value.

A writer entry names a target channel and carries either a fixed value or the node's result, with an
optional mapper. A mapper that returns the skip marker, and a `None` value when the entry asks to skip
`None`, write nothing. A spread entry expands the node's result into several channel writes. Writing
never changes the node's result, so a node without a writer leaves the graph unchanged.

A `Send` is written to the reserved `__pregel_tasks` channel, so the loop schedules its target once
per send; two sends to the same node in one step run it twice. A direct write to the reserved
channel is an invalid-update error that names it, and so is a `Send` whose target is `END`.

## Conditional edges

A conditional edge is a routing function that reads the state, as the source node left it, and
returns one destination or a list of destinations. A path map given as a map translates each returned
key to a node name; a path map given as a list maps each name to itself; with no path map the
returned value is the node name. A returned `Send` passes through unchanged and a list routes to every
destination.

A key that is absent from a given path map is an error that names the key, and nothing is scheduled.
A returned `None` or `START` is an error that says the branch did not return a valid destination, and
a `Send` to `END` is an invalid-update error.

## Tasks and entrypoints

A task is described from a function with an optional name, retry policies, cache policy and timeout
policy. Calling it from an entrypoint or a node returns a future at once, and resolving the future
returns the result; a task may call another task. Without a name the function's name is used, and a
supplied name is the one reported in the stream. A call outside an entrypoint or a graph fails with a
`CallError` rather than run the function unrecorded.

Each task result is saved under the task's identity, so a run resumed from a checkpoint reuses the
saved result and does not call the body again, including a falsy result such as `False`, `0` or the
empty list. A task with a cache policy also stores its result in the graph cache under its namespace
and input key, and `clearCache` on that namespace makes the next call run the task again without
touching the saved checkpoint writes.

`newEntrypoint` turns a one-argument function into a graph. The function receives its input and may
receive the previous return value of the same thread, the run configuration and the runtime. Its
return value is saved as the graph's state and returned to the caller. Without a checkpointer the
previous value is absent on every invocation. `checkedEntrypoint` refuses a generator function and a
function with no parameter, from the shape the caller declares; `newEntrypoint` skips that check. `Final` returns one value to the caller and saves another for the next invocation, so
`previous` receives the saved value, not the returned one.

## Node timeout

`coerceTimeoutPolicy` normalizes a timeout given as a number of seconds, a time span or an existing
policy: absent stays absent, a scalar becomes the run timeout, an existing policy is returned
unchanged once it is checked, and a run or idle timeout of zero or less is an `InvalidUpdateError`
(`run_timeout must be greater than 0` or `idle_timeout must be greater than 0`). The timeout applies
to each attempt of a node, a task or an entrypoint; an expired attempt fails with a `NodeTimeoutError`
that carries the node name, the timeout that expired and its kind (run or idle), which a retry policy
can accept. Until the loop sends progress signals, the idle timeout bounds an attempt like the run
timeout.

---

[Documentation map](../README.md#documentation)
