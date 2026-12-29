# Callbacks and run configuration

The callback layer ports the callback, configuration, retry, root-listener and agent-record parts of
`langchain-core` 1.8.6 that the graph engine and its tests use. It reports the progress of a run to
handlers, carries the configuration of a call, merges and patches that configuration, retries a
failing call, and supplies the console, file and fake pieces around them. It lives in twelve modules
under `LangChain.Core`:

- `LangChain.Core.Callbacks`: the umbrella that re-exports the public names of the layer.
- `LangChain.Core.Callbacks.Base`: the run identifier, the event vocabulary, the handler interface,
  the callback manager record, its errors and the retry state.
- `LangChain.Core.Callbacks.Manager`: the manager operations, the run manager and the dispatchers.
- `LangChain.Core.Callbacks.Config`: the run configuration, its defaults, its ensure, merge and patch
  rules and the function that receives it.
- `LangChain.Core.Callbacks.Retry`: the retry settings, the exponential wait and the retrying calls.
- `LangChain.Core.Callbacks.RootListeners`: the tracer that reports the root run of a call.
- `LangChain.Core.Callbacks.StdOut` and `LangChain.Core.Callbacks.StreamingStdOut`: the console
  handlers.
- `LangChain.Core.Callbacks.File`: the file handler.
- `LangChain.Core.Callbacks.Input`: the colour and print helpers.
- `LangChain.Core.Callbacks.Agents`: the agent action, step and finish records.
- `LangChain.Core.Callbacks.FakeModels`: the fake chat models used by the tests.

`LangChain.Core.Utils.Input` and `LangChain.Core.Agents` re-export the names the messages and
serialization changes expect.

## The event vocabulary

A `RunId` is the text identifier of one run. Every callback event carries an `EventMeta`: the
identifier of the run, the identifier of its parent run when there is one, the tags and the
metadata. The events are the chat model start, the LLM start, the new token, the model end, the
model error, the chain start, the chain end, the chain error, the tool start, the tool end, the tool
error, the retriever start, the retriever end, the retriever error, the retry, the arbitrary text,
the agent action, the agent finish and the custom event.

A chat model start carries the serialized model and one list of messages per call; a chain start
carries the serialized chain and the inputs; a chain end carries the outputs; a tool start carries
the serialized tool, the input as text and the input as data; a tool end carries the output; a
retriever start carries the serialized retriever and the query; a retry carries the attempt number,
the last failure and the delay before the next attempt; a custom event carries a name and free-form
data. The start events, the new-token event, the model end and model error events, the custom event
and the tool start event also carry the tags and the metadata of the run.

## Handlers and their failures

A `CallbackHandler` has a name, a `HandlerIgnore` record, a flag that says whether its failure must
reach the caller, and the function that receives an event. `HandlerIgnore` declares that the handler
ignores models, chat models, chains, agents, retrievers, retries or custom events, and an event of an
ignored class is never delivered to that handler. `noopHandler` accepts every event without acting, and a chat model
start reaches it as an unimplemented event.

A handler that raises does not stop the run. Its failure is written to the manager's log and every
other handler still receives the event; only a handler whose raise flag is set sends its failure to
the caller. A handler that does not implement chat model start receives the equivalent LLM start
instead, with each batch of messages rendered as one prompt string, so a batch holding
`HumanMessage("hello")` becomes the prompt `Human: hello`. The other events have no fallback: a
missing implementation is reported and skipped.

## The callback manager

A `CallbackManager` keeps its handlers and its inheritable handlers in two separate lists, next to a
parent run identifier, tags and inheritable tags, metadata and inheritable metadata, and the log
sink for handler failures. Adding a handler appends it to the handler list and, when inheritance is
asked, to the inheritable list. Removing a handler removes it from both lists and succeeds when it
is in only one. Setting the handlers replaces both lists.

Adding tags moves a tag that is already present to the end and then appends the new tags, so
`["a", "b"]` followed by `["a", "c"]` gives `["b", "a", "c"]`; removing a tag removes it from both
tag lists. Adding metadata merges it per key and merges the nested `lc_versions` map one level
deeper, with the new value winning; removing a key removes it from both metadata maps.

A copy of a manager is independent of its source. Merging two managers combines the two handler
lists and the two inheritable handler lists each on its own, keeps the parent run identifier of the
first manager that has one, and combines the tags without duplicates and the metadata per key.

## Configuring a manager

A `ConfigureOptions` record carries the inheritable callbacks, local callbacks, inheritable tags,
local tags, inheritable metadata and local metadata, and `configureManager` builds a manager from
them. The inheritable callbacks are both handlers and inheritable handlers of the new manager, while
the local callbacks are handlers only; inheritable tags and metadata are inheritable and local ones
are not. A list of inheritable callbacks is copied,
so emptying the caller's list leaves the manager unchanged. When the inheritable callbacks are
already a manager, its handlers, inheritable handlers, tags, metadata and parent run identifier are
copied and the local values are added on top.

## Run managers and start events

A `RunManager` carries the identifier of its run, its parent identifier, the handlers, the
inheritable handlers, the tags, the inheritable tags, the metadata, the inheritable metadata and the
log sink. `childManager` produces the manager a called run starts from: its parent run identifier is
the run's identifier, it takes the inheritable handlers, tags and metadata of the parent, and it does
not inherit the parent's non-inheritable handlers, tags or metadata. The child manager accepts one
extra tag that is not inherited further; the retry of a call uses `retry:attempt:<n>` from attempt
`2` on.

A `StartOptions` record carries the optional run identifier of the first run, the invocation
parameters, the call options and the batch size of a start event. `onLlmStart`, `onChatModelStart`,
`onChainStart`, `onToolStart` and `onRetrieverStart` generate a run identifier when the caller did
not give one and return the run manager that reports the end or the error of the run. A chain start, a tool start and a retriever start return one run manager. An
LLM start and a chat model start return one run manager per prompt and per batch of messages; a
given identifier is used by the first run only and the following runs get fresh identifiers, so two
runs of one call never share an identifier. The event reporters `llmNewToken`, `llmEnd`, `llmError`,
`chainEnd`, `chainError`, `agentAction`, `agentFinish`, `toolEnd`, `toolError`, `retrieverEnd`,
`retrieverError`, `sendText` and `retryEvent` each honour the ignore flags of the handler.

## Custom events and chain groups

`onCustomEvent` on a manager and `dispatchCustomEvent` on a configuration dispatch a custom event
from inside a run to the handlers of that run. The event carries the identifier of the active run,
its tags including the inherited ones and its metadata including the inherited ones. A dispatch with
no active run fails with an error that says a parent run is required and dispatches nothing; a
dispatch refuses a keyword argument besides the name, the data and the configuration with an error
that tells the caller to put the extra value in the data. A handler that ignores custom events
receives neither.

A `GroupOptions` record carries the name and the inputs of a group, and `withChainGroup` reports
several calls as one chain run. Opening a group with a name dispatches a chain start with that name
and the given inputs and yields a `ChainGroup` whose child runs have the group run as parent. When the body returns normally and the group was not ended explicitly, the
group dispatches a chain end with the empty outputs. When the body raises and the group was not
ended, the group dispatches a chain error carrying the failure and re-raises it. An explicit end
prevents the automatic end or error from being dispatched a second time.

## The run configuration

A `RunnableConfig` carries `tags`, `metadata`, `callbacks`, `run_name`, `max_concurrency`,
`recursion_limit`, `configurable` and `run_id`, and keeps any extra key until the configuration is
ensured. `defaultRunnableConfig` has no tags, metadata, callbacks, run name or run identifier, no
maximum concurrency, the recursion limit `25` and an empty configurable map. The callbacks are
none, a list of handlers or a callback manager.

`ensureConfig` fills the missing keys with the defaults, copies the tags, metadata, callbacks and
configurable map instead of sharing them with the input, folds every key outside the eight into
`configurable`, and leaves the input unchanged. A configurable key named `model` or `checkpoint_ns`
whose value is text is also copied into the metadata under the same name when the metadata does not
already hold that key.

`mergeConfigs` merges configurations from left to right. Tags become a sorted list without
duplicates; metadata merges per key with the later value winning, except the nested `lc_versions`
map, which merges one level deeper so the versions of several packages coexist; `configurable`
merges per key with the later value winning. Two callback lists concatenate, a list and a manager
add the list to a copy of the manager as inheritable handlers, and two managers merge. A recursion
limit equal to the default `25` does not replace a limit already present, while any other limit
replaces it. The other keys keep the later value when it is set and the earlier one otherwise, and
neither input changes.

`patchConfig` applies a `ConfigPatch` to an existing configuration: a field left absent keeps its
value, replacing the callbacks also removes the run name and the run identifier because they belong
to the run the old callbacks observed, and configurable values merge per key with the patch winning.
`configCallbackManager`, `configRunId`, `configurableValue`, `configRecursionLimit` and
`configsForBatch` read the manager, the run identifier, a configurable value, the recursion limit
and the per-input configurations of a batch.

## The configuration of a function

`callWithConfig` gives the configuration of a run to a function that asks for it. A function that
takes a configuration receives the configuration of its call with the callback manager of the call's
own run as its callbacks, so a custom event or a nested call it makes belongs to that run and not to
its parent. A function that takes a run manager receives the run manager of the call, and a function
that takes neither is called with its input alone. The library keeps no global, thread-local or
ambient current configuration: a nested call receives its parent's configuration as an explicit
value, and no function reads a configuration from the environment.

## Retrying a call

`retryCall` retries a call that fails. A `RetrySettings` names the failure types to retry or a
predicate over the failure, the maximum number of attempts, whose default is `3`, the switch for the
exponential wait, whose default is on, and the `ExponentialJitter` initial wait, maximum wait, base
and jitter of that wait. A failure the retry does not accept reaches the caller after the first attempt. A failure it
accepts is retried until an attempt succeeds or the maximum is reached, and then the last failure
reaches the caller. The wait before attempt `n`, counted from `1`, is the exponential wait of the
call with jitter added when it is on; `retryDelayFor` returns that wait. From the second attempt on,
the call carries the extra tag `retry:attempt:<n>`.

`retryBatch` retries only the inputs that failed, keeps the results in input order and runs an input
that succeeded only once. Streaming and transformation are not retried.

## Root listeners

`rootListenersTracer` builds a tracer from a `RootListeners` record holding one start listener, one
end listener and one error listener. The start listener is called once, when the first run is
created, with that run and the configuration of the call. The end listener is called once when the
root run ends without an error and the error listener once when it ends with an error; a run that is
not the root run calls none of the three. A listener that takes a configuration receives the
configuration of the call, and a listener that takes only the run receives the run alone.

## Console and file handlers

`stdOutHandler` prints the progress of a run to standard output. A chain start prints a blank line
and a bold line `> Entering new <name> chain...`, where the name is the name given with the event,
else the name of the serialized chain, else the last element of its identifier, else `<unknown>`. A
chain end prints `> Finished chain.`, and the handler also prints the log of an agent action and an
agent finish and the output of a tool end with its observation prefix before it and its LLM prefix
after it when those are given. It accepts a colour, overridden per call. `streamingStdOutHandler`
writes each new token to standard output and flushes after each token.

`fileHandler` and `FileCallbackHandler` write the same progress messages as the console handler to a
file, without the colour codes. The file is opened when the handler is created, in the mode the
caller gives, append by default, and with UTF-8 encoding, and it is closed when the handler is
closed or used as the body of a context; `withFileHandler` wraps that use. Writing after the file
was closed fails with an error that says the file is not open.

## Colours and printing

`getColorMapping` maps item names to the five colours `blue`, `yellow`, `pink`, `green` and `red` in
that order and repeats from `blue` for a sixth item; a colour passed as excluded is skipped, and
excluding all five fails with an error that says no colour is available. `getColoredText` wraps a
text in the escape sequence of its colour and in bold, `getBoldedText` wraps a text in the bold
escape sequence, and `printText` writes a text to the given output or to standard output with the
requested colour and end text and flushes when the output is a file.

## Agent records

`AgentAction` carries the tool name, the tool input as text or data, and a log;
`AgentActionMessageLog` adds the messages that produced it; `AgentStep` carries an action and its
observation; `AgentFinish` carries a map of return values and a log. Each record declares whether it
is serializable and its namespace, so the serialization layer can write and read it; an agent action
and an agent finish declare the namespace `["langchain", "schema", "agent"]` and their types
`AgentAction` and `AgentFinish`.

`actionToMessages` returns the message log of a message-log action and, for a plain action, one AI
message holding its log. `observationToMessages` returns, for a plain action, a human message holding
the observation as text with a non-text observation rendered as JSON, and for a message-log action a
function message named after the tool. `finishToMessages` returns one AI message holding the log of
an agent finish.

## The fake models

`LangChain.Core.Callbacks.FakeModels` is public test support for the rest of the changes. It
exposes `FakeMessagesListModel`, `FakeListModel`, `FakeChatModel`, `GenericFakeChatModel` and
`ParrotFakeChatModel`, each with its constructor. A message-list model returns the messages of its
list in order and cycles back to the first after the last. A string-list model does the same for its strings, streams the characters of its next string
one chunk at a time and marks the last chunk as the last position; it fails with its own error when
its configured chunk number is reached, and its batch keeps the input order and runs its inputs
without concurrency. A simple model always answers `fake response` and names itself
`fake-chat-model`. A generic model takes an iterator of messages or strings, returns the next one,
and streams an AI message by splitting its content on whitespace while keeping the whitespace and
reporting each piece through the run manager's new-token event. A parrot model returns the last
message it receives and fails with an error that says the message list cannot be empty when it
receives none.

---

[Documentation map](../README.md#documentation)
