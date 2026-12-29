# Tracers

The tracer layer ports the tracer parts of `langchain-core` 1.8.6 that the graph engine and its tests
use. A tracer records the progress of a run for later inspection and reporting. It observes the same
events as the handlers — the chat model start, the LLM start, the new token, the model end, the model
error, the chain start, the chain end, the tool start and the tool end — but instead of acting on them
it stores them as run records, collects the runs of a call, prints them, scores an evaluation and
adapts a tracer to a callback manager. It lives in ten modules under `LangChain.Core.Tracers`:

- `LangChain.Core.Tracers`: the umbrella that re-exports the public names of the layer.
- `LangChain.Core.Tracers.Schemas`: the data model of the layer. The run schema records the run
  identifier, the child run identifier, the tags and metadata of a run, and the tracer context
  carries the run identifiers and the tags and metadata that a tracer needs to report its events.
- `LangChain.Core.Tracers.Context`: the tracer context. It carries the run identifiers and the tags
  and metadata that a tracer needs to report its events.
- `LangChain.Core.Tracers.Base`: the tracer interface and its base implementation. A tracer declares
  the events it reports, and the base tracer opens and closes runs through the core, creating and
  completing runs, and reports token and retry events.
- `LangChain.Core.Tracers.RunCollector`: the run-collector tracer. It collects the runs of a graph
  into a list, keyed by their run identifier.
- `LangChain.Core.Tracers.StdOut`: the standard output tracer. It prints the name of each run and
  the child runs of an agent to standard output.
- `LangChain.Core.Tracers.Usage`: the token and cost usage tracer. It accumulates the input and
  output tokens and the input and output costs of the runs it observes.
- `LangChain.Core.Tracers.Exporter`: the export tracer. It serializes the runs it observes into a
  stream of JSON values.
- `LangChain.Core.Tracers.Evaluation`: the evaluation tracer. It evaluates the runs it observes
  against a set of assertions.
- `LangChain.Core.Tracers.OpenTelemetry`: the OpenTelemetry tracer. It reports the runs it observes
  as OpenTelemetry spans.

## Event streams and run logs

`LangChain.Core.Tracers.Stream` lets a caller watch a run while it executes, in two forms. Both
return a pull stream (`Stream`): `streamNext` returns the next item, or `Nothing` once the stream
has ended, and the end is sticky. Nothing runs ahead of the reader. The Haddock documentation of
each module gives the exact signatures and guarantees.

- **Event stream**: `streamEvents` yields `StreamEvent` values for the start, the chunks and the
  end of every run of a call, in the order the call produces them. An `EventFilter` (by name,
  run type or tag) selects which runs are reported.

- **Run log stream**: `streamRunLog` yields `RunLogPatch` values, each a list of JSON patch
  operations (`LogOperation`, with `PatchOp` add, replace or remove) that build the run state
  document step by step. `streamRunLogs` yields the accumulated `RunLog` after each patch.
  `applyPatch` and `combinePatches` rebuild the state from the patches.

Both handlers are ordinary `CallbackHandler`s of `LangChain.Core.Callbacks.Base`, so a callback
manager feeds them the library's own events and logs their internal errors instead of raising
them to the caller. Both are also a `StreamingHandler`: a tap that takes a run's output stream
and returns the same chunks, observing each one as it is read. The first tap of a run emits one
`on_<type>_stream` event per chunk; a later tap passes its chunks through.

The module also provides in-memory streams (`streamOfList`, `newMemoryStream`), the handler
plumbing for attaching a stream to a run configuration (`addConfigHandler`, `configWithRunId`),
and time-ordered UUID v7 identifiers (`uuid7`, `uuid7FromNanos`, also exported by
`LangChain.Core.Utils.Uuid`). Run identifiers issued by the callback manager are UUID v7 too.

---

[Documentation map](../README.md#documentation)
