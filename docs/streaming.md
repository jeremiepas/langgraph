# Streaming a graph run

A graph run can be streamed to its caller as typed parts, protocol events and projections. The
layer is a port of `langgraph/stream` and of the tool-call stream of `langgraph/prebuilt`. It lives
in nine modules:

- `LangGraph.Stream.Source`: the pull `Stream`, `streamOfList` and `streamTee`.
- `LangGraph.Stream.Types`: `Namespace`, `StreamPart`, `PartPayload`, `MessageChunk`, the task,
  debug and tool-call payloads, and the protocol event with `convertToProtocolEvent` and
  `protocolEventJSON`.
- `LangGraph.Stream.Channel`: the single-consumer `StreamChannel`.
- `LangGraph.Stream.Mux`: the multiplexer, the transformer record and the projections.
- `LangGraph.Stream.Transformers`: the built-in projections.
- `LangGraph.Stream.Lifecycle`: the lifecycle and subgraph transformers and the subgraph handles.
- `LangGraph.Stream.Run`: the run stream, `interleave` and abort.
- `LangGraph.Stream`: the umbrella that re-exports the stream modules.
- `LangGraph.Prebuilt.ToolCall`: the tool-call handle and its transformer.

## Stream modes and parts

A run streams in the eight modes of `LangGraph.Types.StreamMode`: `values`, `updates`, `messages`,
`custom`, `checkpoints`, `tasks`, `debug` and `tools`. A `StreamPart` carries its mode, its
namespace and its payload; a `values` part also carries the interrupts of its step. Parts arrive in
the order the graph produced them, for one mode or for several.

A protocol event wraps a part: its type is `event`, its method is the mode name, and its parameters
hold the namespace as a list of text segments, a timestamp in milliseconds since the epoch, the
payload, and the interrupt list for a `values` event. The root multiplexer numbers every event with
a sequence number that starts at `1` and strictly increases; a child multiplexer assigns none.
Order events by the sequence number, never by the timestamp, which can go backwards. A push onto a
named channel also produces an event, whose method is the channel name for a native projection and
`custom:<name>` otherwise.

## Projections

Each projection captures only the parts of its own mode at the run's own scope and leaves the
parts of deeper subgraphs out; none of them removes its parts from the main event log.

- `values`: whole-state snapshots. It also records whether the run was interrupted and the
  interrupt payloads it saw.
- `updates`: one node-name-to-update map per node.
- `custom`: the payloads written with the stream writer, of any type.
- `checkpoints`: the state-snapshot format (`config`, `metadata`, `values`, `next`,
  `parent_config`, `tasks`). It is empty when the graph has no checkpointer.
- `debug`: step envelopes with a `step`, a `timestamp`, a `type` among `checkpoint`, `task` and
  `task_result`, and the matching payload.
- `tasks`: task start payloads (`id`, `name`, `input`, `triggers`) and task result payloads (`id`,
  `name`, `error`, `interrupts`, `result`).
- `messages`: one `MessageStream` handle per LLM call, pushed as soon as the message starts. A
  handle holds the optional identifier and node name, the chunks, the text deltas, the final output
  and the terminal error. Chunks are routed by run identifier, so two concurrent calls keep two
  handles; a `tool`-role message creates no handle, and a finalized message returned by a node gives
  a handle that is already complete. A failed run fails every open handle.

The modes requested from the graph are the union of the modes the registered transformers declare.
The default run registers `values`, `messages`, `lifecycle` and `subgraphs`, which together request
`values`, `messages` and `tasks`. A mode whose transformer is not registered is not requested, and
its projection does not exist.

## The stream channel

A `StreamChannel` accepts exactly one subscriber; a second subscription fails with an error that
names the channel. A push before the subscriber exists is dropped, and an item is not kept after it
is consumed. A closed channel ends its stream; a failed channel delivers the items already queued
and then raises its error. A push onto a closed or failed channel fails. `channelTee` fans a channel
out into a number of independent branches that each receive every item; fewer than one branch fails.

## The multiplexer

Transformers are registered in a deterministic order, and every event goes through all of them in
that order. Those flagged `before_builtins` come first, and the supplied order is kept within each
lane. Two transformers that contribute the same projection key are rejected with an error that names
the key and both owners. A transformer that rejects an event only removes it from the main log: the
transformers after it still see it, and the side effects already produced stay.

Closing calls every finalizer, closes every projection and the main log, and re-raises the first
finalizer error afterwards. Failing calls every fail hook, fails every projection and the main log,
and goes on when a hook itself fails.

## The run stream

A run stream gives read access to its projections, its extensions and its raw event log. `runOutput`,
`runInterrupted` and `runInterrupts` drive the run to completion and raise its error when it ended
with one; they follow the `values` events at the run's own scope even when no `values` projection is
registered. Asking for a projection that is not registered fails with an error that lists the
registered names. `runAbort` is idempotent, closes the source and the multiplexer, and is what
leaving the run's scope does. An error comes out of every path: the output, a projection and the raw
log.

`interleave` merges projections of one element type in the strict order their items were pushed,
not in round-robin order, and each item carries the name of its projection. It subscribes the named
channels, releases them when it ends or raises, fails on a name that has no projection, and raises
the error of a failed channel after the items already available.

## Subgraphs and lifecycle

The `subgraphs` projection yields a handle for each subgraph, discovered from the first `tasks`
event of a namespace one level below the run's scope. A handle carries its path, an optional graph
name, an optional trigger call identifier and a status among `started`, `completed`, `failed`,
`interrupted` and `drained`. A direct child appears on the parent's projection, and a grandchild on
the child handle's own projection. The parent's task result sets the terminal status. Finalizing
completes the handles still open; failing sets `interrupted` for a graph interrupt, `drained` for a
drained run and `failed` with the error text otherwise. A child needs a multiplexer built from
transformer factories: with pre-built transformer values `muxMakeChild` fails with
`ChildMuxNeedsFactories`, and the subgraph transformer emits no handle for the namespace.

The `lifecycle` projection yields one payload per subgraph event: the event, the namespace, an
optional graph name, trigger call identifier, cause and error text. `started` is emitted once per
namespace strictly below the run's scope, at every depth, only when the last segment carries a task
identifier. A terminal payload is emitted once per tracked namespace; interrupts win over an error.
The `tasks` events that drive this inference are removed from the main event log.

## The tool-call stream

`LangGraph.Prebuilt.ToolCall` gives one `ToolCallStream` per tool call, built from `tools` events.
A handle holds the call identifier, the tool name, the optional input, a stream of output deltas,
the terminal output, the terminal error and a completion flag. `tool-started` pushes the handle,
`tool-output-delta` appends to the handle of its identifier, `tool-finished` sets the output and
completes it, and `tool-error` sets the error text and completes it. A tool message output, or its
serialized constructor form, is unwrapped to the message content. The transformer projects only the
events at its own scope, passes `tools` events through to the main log, completes open handles with
an empty output on a normal end and fails them on a failure.

## Writing a transformer

A transformer declares the modes it consumes, whether it runs before the built-ins, and whether its
projection keys are native. It supplies an initial projection of named channels, a process step that
returns whether to keep the event, an optional finalizer and an optional fail hook, and it receives
the owning multiplexer at registration. A native key is readable as a direct accessor of the run and
through the extensions map, including a key contributed from outside the library.

## The consumer's pace

Every projection is a pull stream advanced in `IO`, and no background thread is created. The graph
advances only when a consumer asks for the next item, and one advance pulls at most one part. A
projection with no subscriber accumulates nothing, and a consumer that reads one item at a time
leaves at most one item buffered. A consumer that stops reading stops the graph for the projections
it alone drives. With two consumers at different speeds, the faster one advances the graph and the
slower one's subscribed channel keeps the items it has not read; closing or aborting the run
releases every buffer. A slow consumer paces the run and loses nothing it subscribed to.

---

[Documentation map](../README.md#documentation)
