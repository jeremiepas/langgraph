# State graphs and the prebuilt agent

The state-graph layer follows `langgraph.graph` and `langgraph.prebuilt` of the Python library. A
graph is declared from a schema, assembled with a builder, compiled into a runnable graph and run
by the Pregel loop. No model provider is a dependency: a chat model is a record of functions.

## Declared graph schema (`LangGraph.Graph.Schema`)

A schema is an explicit list of fields. Each field has a name, a channel kind from the channels
layer, an optional initial value and, for a managed field, a managed-value specification. The schema
also says how a partial update record is read into and written out of the state record. A builder
takes a state schema, defaults its input and output schemas to it, and accepts an optional context
schema.

- A field absent from an update leaves its channel unchanged; a field named in an update that the
  schema does not declare is ignored.
- A managed field is accepted in the state schema and refused in an input or output schema, with an
  error that names the field.
- Two schemas that give one field different channel kinds fail with an error naming the field.

## Building a graph (`LangGraph.Graph.State`)

- **Nodes**: `addNode` registers a node by name with a body and optional per-node policies;
  `addDeferredNode` registers one whose body `setNode` supplies later. A name must be unique and must
  not be `__start__`, `__end__`, or contain `|` or `:`; the error names the node and the reason.
- **Edges**: `addEdge` links one source to one target, `addJoin` links several sources to one target
  that runs once after every source has completed. An edge cannot leave `__end__` or enter
  `__start__`, and an unknown source or target fails at the call, naming it. Several plain edges
  leaving one source are all taken.
- **Conditional edges**: `addConditionalEdges` takes a routing function that returns one route key
  or a list of keys, and an optional path map from keys to node names or `__end__`. Without a map
  the key is itself a node name. A duplicate branch name on one source fails; a mapped target that
  does not exist fails at compile.
- **Shortcuts**: `addSequence` adds nodes in order with an edge between each pair (an empty sequence
  or a repeated name fails); `setEntryPoint`, `setConditionalEntryPoint` and `setFinishPoint` are the
  edges from `__start__` and to `__end__`.
- **Compile**: validation refuses a graph with no edge leaving `__start__`, an unknown edge or branch
  endpoint, an interrupt naming an unknown node, and a node without a body. The runnable graph
  carries the four schemas, the start channel, one branch channel per conditional edge, one barrier
  channel per join, and the node policies resolved against the builder defaults (a policy set on a
  node wins). After compile, adding a node or an edge is an error and does not alter the compiled
  graph.

## Messages (`LangGraph.Graph.Message`)

A `Message` has an identifier, a role (human, assistant, system, tool), content, a list of tool calls
(identifier, name, JSON arguments) and an optional tool result identifier. A message-like value, such
as a `(role, text)` pair or an object with `role`, `content` and optional `id`, is converted to a
message; a message without an identifier receives a unique one when it enters the state.

`addMessages` is the reducer: it appends messages with a new identifier, replaces in place those
whose identifier exists, and removes by identifier on a removal marker (an absent identifier is an
error naming it; a repeated removal removes nothing). A remove-all marker drops everything written
before it in the same update. It accepts empty lists and a single message, and returns a new list.
`MessagesState` has the single field `messages`, backed by `addMessages` with an empty initial list,
and is usable as a builder state schema as it is.

## Runtime (`LangGraph.Runtime`)

A node receives a `Runtime`: context, store, stream writer, heartbeat, previous return value,
execution information and run control. `defaultRuntime` has no context, store, previous value or
execution information, a writer and a heartbeat that do nothing, and reports no drain.
`mergeRuntime` takes the other runtime's fields when present and never erases a field with an absent
one; `overrideRuntime` replaces the named fields exactly, including with nothing.
`patchExecutionInfo` fails when no execution information is set.

## Prebuilt agent layer (`LangGraph.Prebuilt`)

- **`LangGraph.Prebuilt.Model`**: `ChatModel`, a record of functions to invoke with messages and a
  runtime, bind tools, and produce a structured response. A scripted model needs no provider or
  network.
- **`LangGraph.Prebuilt.Tool`**: `Tool`, a record with a name, description, JSON input schema,
  injected arguments, a return-directly flag and a call from JSON arguments to a result or an error.
  A tool may declare the whole state, one state field, the store, the runtime or the call
  identifier as injected: these leave the input schema and overwrite model-supplied values.
- **`LangGraph.Prebuilt.ToolNode`**: runs the tool calls of the last assistant message in parallel
  and returns one tool message per call, in call order; the output shape follows the input shape
  (mapping to mapping, list to list). An unknown tool gives the error message
  `Error: <name> is not a valid tool, try one of [<names>].`. Invalid arguments are reported as an
  error message by default and a raising tool propagates; the error policy can catch everything,
  use a fixed text, catch listed types, format with a function, or catch nothing.
  `toolsCondition` returns `tools` when the last message is an assistant message with tool calls and
  `__end__` otherwise.
- **`LangGraph.Prebuilt.Validation`**: `validationNode` checks the tool calls of the last assistant
  message against registered validators without running the tools; a valid call returns its
  validated arguments, an invalid one an error message with the validator's text.
- **`LangGraph.Prebuilt.Agent`**: `createReactAgent` assembles the `agent` and `tools` loop from a
  chat model, tools and options (prompt as text, message or function, response format, `v1` or `v2`
  routes, pre/post-model hooks, checkpointer, store, interrupts, name and debug). The state schema
  must hold `messages` and `remaining_steps`, plus `structured_response` with a response format. A
  return-direct tool ends the run, and the agent stops when the remaining-step limit is reached.
  Every tool call in the history must have a result before the model is called.
- **`LangGraph.Prebuilt.Interrupt`**: the human-review records `HumanInterruptConfig`,
  `ActionRequest`, `HumanInterrupt` and `HumanResponse`.
