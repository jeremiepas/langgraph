# Agent2Agent protocol

The library also speaks version 1.0 of the [Agent2Agent](https://a2a-protocol.org) (A2A) protocol
over its JSON-RPC binding. The protocol layer does not depend on the graph engine: the data model,
the client, the WAI server and the in-memory task store work in any program that depends on this
package.

The protocol is in the modules under `Network.A2A`: five public modules and three internal helpers:

- `Network.A2A.Types`: the data model and its JSON encoding.
- `Network.A2A.JsonRpc`: the JSON-RPC envelope, the error codes and the protocol version.
- `Network.A2A.TaskStore`: the task store interface and its in-memory implementation.
- `Network.A2A.Client`: discovery of the agent card and the calls a client makes.
- `Network.A2A.Server`: the WAI application and the agent handler it runs.
- `Network.A2A.Internal.Json`, `Network.A2A.Internal.Sse` and `Network.A2A.Internal.Streams`: the
  encoding helpers, the event-stream parser and the fan-out to subscribers.

## The data model

A `Task` is an identifier, an optional context identifier, a `TaskStatus`, zero or more `Artifact`s,
zero or more history `Message`s and optional metadata. A `TaskStatus` couples a `TaskState` with an
optional message and an optional timestamp. `isTerminal` reports that completed, failed, canceled
and rejected never change again; `isInterrupted` reports that input-required and auth-required wait
for the client. `taskStateName` gives the protocol name of a state, and `taskText` joins the text
of a task's artifacts.

A `Message` has an identifier, optional context and task identifiers, a `Role`, one or more
`Part`s, optional metadata, extension URIs and referenced task identifiers. A `Part` holds exactly
one of a text, raw bytes, a URL or a JSON value through `PartContent`, plus optional metadata,
filename and media type. `textPart`, `dataPart`, `urlPart` and `rawPart` build the four kinds;
`partsText`, `messageText`, `newMessage` and `newId` are the conveniences around them. An
`Artifact` has an identifier, an optional name and description, one or more parts, optional
metadata and extension URIs; `artifactOf` builds one.

`TaskStatusUpdateEvent` and `TaskArtifactUpdateEvent` report a change of a task to its subscribers;
an artifact update carries the `append` and `lastChunk` flags, and an absent flag reads as false.
`StreamResponse` is exactly one of a task, a message, a status update or an artifact update.

The parameters of the six core methods have a record each: `SendMessageRequest` and its
`SendMessageConfiguration` for `SendMessage` and `SendStreamingMessage`, `GetTaskRequest`,
`CancelTaskRequest`, `SubscribeToTaskRequest`, `ListTasksRequest` and `ListTasksResponse`.
`SendMessageResponse` is exactly one of a task and a message. `sendRequest`, `defaultConfiguration`
and `defaultListTasksRequest` build the common cases: the default configuration waits for the task
with the whole history, and the default listing asks for 50 tasks a page without their artifacts.

An `AgentCard` describes an agent: its name, description, ordered `AgentInterface`s, optional
provider, version, optional documentation URL, `AgentCapabilities`, security schemes and
requirements as JSON, default input and output media types, `AgentSkill`s, signatures as JSON and
an optional icon URL. An interface is a URL, a protocol binding, an optional tenant and a protocol
version; a skill is an identifier, a name, a description, tags, examples, input and output media
types and security requirements. `noCapabilities` is the capability set of an agent that declares
no optional feature, and a capability that is absent reads as not supported.

## JSON encoding

The encoding follows the protocol rather than the protocol buffer definition. Every field name is
camelCase, so `messageId`, `contextId`, `taskId`, `referenceTaskIds`, `defaultInputModes` and
`lastChunk` are the keys that are read and written. An enumeration is its protocol name, a
timestamp is an ISO 8601 UTC string of the form `YYYY-MM-DDTHH:mm:ss.sssZ`, and raw bytes are a
base64 string. Both the standard and the URL-safe alphabets are read, with or without padding; the
library writes the standard alphabet.

A field that is absent decodes to the default of its type: an empty text, an empty list, false for
a flag, and no value for an optional message or scalar. A field the library does not know is
ignored, so a newer peer can add one. A field the protocol marks as required must be present; its
absence fails the decode with the invalid-parameters error.

## The JSON-RPC envelope and its errors

`RpcRequest` is the version string `2.0`, an identifier that is a text, a number or null, a method
name and optional parameters. `RpcResponse` is the version `2.0`, the identifier of the call it
answers and exactly one of a result and an error. An identifier is echoed as it was sent, including
null, so a client can pair an answer with its call. A document whose `jsonrpc` member is not `2.0`
is refused as an invalid request.

The envelope carries the method names of the protocol: `SendMessage`, `SendStreamingMessage`,
`GetTask`, `ListTasks`, `CancelTask`, `SubscribeToTask`, `CreateTaskPushNotificationConfig`,
`GetTaskPushNotificationConfig`, `ListTaskPushNotificationConfigs`,
`DeleteTaskPushNotificationConfig` and `GetExtendedAgentCard`.

`A2AError` names the errors of JSON-RPC and of the protocol. `errorCode` gives the number of an
error, `errorFromCode` reads an error back from its number, `errorReason` gives the reason a
protocol error carries and `standardMessage` the message it uses when nothing more precise is
known. The five standard errors are `-32700` for invalid JSON, `-32600` for an invalid request,
`-32601` for an unknown method, `-32602` for invalid parameters and `-32603` for an internal error.
The nine protocol errors are `-32001` for a task not found, `-32002` for a task not cancelable,
`-32003` for push notifications not supported, `-32004` for an unsupported operation, `-32005` for
a content type not supported, `-32006` for an invalid agent response, `-32007` for an extended
agent card not configured, `-32008` for an extension the client did not declare and `-32009` for a
version not supported.

`rpcError` builds the error object of an error with a message, and `rpcErrorWith` adds the metadata
a server knows, such as the task identifier. A protocol error carries the `ErrorInfo` detail with
its reason and the domain `a2a-protocol.org`; `invalidParams` builds the `BadRequest` detail whose
field violations name the fields that failed. The other standard errors carry no data. `errorOf`
reads the error of an error object back.

## The protocol version

`protocolVersion` is `1.0` and `protocolBinding` is `JSONRPC`. A server reads the requested version
from the `A2A-Version` request header and, when the header is absent, from the request parameter of
the same name. When both are absent or empty the version is `0.3`. Only the major and the minor
number are compared, so `1.0.1` is the version `1.0`, and every version other than `1.0` is
answered with `VersionNotSupportedError` (`-32009`), including `0.3` and a value that is not a
version. A client sends `A2A-Version: 1.0` on every request it makes. `ProtocolVersion`,
`parseVersion` and `negotiate` hold this rule.

## The client

`Client` is built over a caller-supplied `http-client` `Manager` and a base URL. `fetchAgentCard`
reads the card at `<base URL>/.well-known/agent-card.json`; `clientFromCard` builds a client from a
card already read, and `newClient` fetches and builds in one step. `Endpoint` is the interface the
client selected and `ClientError` the failures it reports.

The client uses the first interface of the card whose protocol binding is `JSONRPC` and whose major
and minor version are `1.0`, and copies the tenant of that interface into every request,
omitting it when the interface has no tenant. It reports a card it cannot fetch, a card with no
interface it can speak and a card it cannot decode as distinct errors, and it refuses a streaming
call on a card that does not declare streaming without opening a connection.

`sendMessage` sends a message and returns the task the agent created or the direct message it
answered. It waits for a terminal or interrupted state unless the configuration asks to return
immediately, and returns a server error with its code and detail. `sendStreamingMessage` and
`subscribeToTask` read a server-sent event stream and hand every event to a caller-supplied
callback in order; the parser reassembles an event split across chunks and reads several events
that arrive in one chunk. `getTask` takes an optional history length, `listTasks` takes the filter
and the page of the request, and `cancelTask` returns the task the server answers with.

The client reports five distinct failures, so a caller can tell a network fault from a refused
task: a failure to reach the server, an HTTP status other than a success, an answer it cannot
decode, a JSON-RPC error and a truncated event stream.

## The server

`newServer` builds a `Server` from a `ServerConfig`, which holds the agent card, the JSON-RPC path
and the body bound `serverMaxRequestBytes` (1 048 576 bytes by default). `serverApplication` is the
WAI application. `AgentHandler` is the function the server calls once per incoming message, in a
thread of its own, with the task, the message, an `AgentJob` to publish status and artifact
updates and observe a cancellation, and it answers with an `AgentOutcome`.

The application answers `GET /.well-known/agent-card.json` with the card as `application/json`, an
`ETag` derived from the card's version and a `Cache-Control` max age of 3600 seconds, and answers
304 with no body when the request carries that `ETag` in `If-None-Match`. It answers a method other
than `GET` on that path with 405. It answers a `POST` to its JSON-RPC path as a JSON-RPC 2.0
endpoint: the six core methods are dispatched, the four push notification methods answer `-32003`,
an unknown task answers `-32001`, undecodable parameters `-32602`, an unknown method `-32601` and a
document that is not a JSON-RPC 2.0 request `-32600`. A body that is not JSON gives `-32700`; every
JSON-RPC error is an HTTP 200 answer holding the error object and the identifier of the call, or
null when it could not be read. A body above the bound is answered with 413 and is not processed.
Another path gives 404 and another method on the JSON-RPC path gives 405.

The server owns every state transition and every write to the task store. It creates a task in
`TASK_STATE_SUBMITTED`, moves it to `TASK_STATE_WORKING` before the handler runs, appends the
incoming message and every message the handler publishes to the history in order, and stops at the
first terminal state. A message that names an unknown task gives `-32001`, a message whose context
identifier disagrees with its task gives `-32602`, a message for a terminal task gives `-32004`, a
message naming only a context identifier opens a new task in that context, and a message naming a
task continues it, from an interrupted state back to `TASK_STATE_WORKING`. An exception escaping
the handler ends the task in `TASK_STATE_FAILED` with a status message rather than failing the
call.

A send that does not ask to return immediately waits for a terminal or interrupted state and
answers with the task as it then is; with `returnImmediately` it answers as soon as the task exists
and the handler continues in the background. The flag has no effect on a direct answer. A
streaming send and a subscription answer with `text/event-stream`, each event a `data:` field
holding one JSON-RPC answer. The stream of a send begins with the task, or with the single message
of a direct answer, and closes at the terminal state; a subscription begins with the current task
and closes at the first terminal state. Several subscribers of one task each receive every event
in the same order, and closing one does not affect another. A subscription to an unknown task gives
`-32001` and to a terminal task `-32004`, both as a JSON answer and not as a stream.

`CancelTask` moves a submitted or working task to `TASK_STATE_CANCELED`, publishes that status to
its subscribers and makes the cancellation visible to the handler; a terminal task, including one
already canceled, gives `-32002` and an unknown task `-32001`. `ListTasks` filters on the context
identifier, the state and the status timestamp (at or after the given time), sorts from the most
recent status timestamp to the oldest, and takes a page size between 1 and 100, defaulting to 50. A
page size outside that range or a token the server did not issue gives `-32602`. The answer always
carries `nextPageToken`, empty on the last page, and `totalSize`, the number of tasks that match
before paging. Without `includeArtifacts` the `artifacts` member is absent rather than empty; a
history length of 0 omits `history`, a length of N keeps the last N messages and an absent length
keeps all of them. `trimTask` applies the same trimming to a task.

The server refuses an operation whose capability the card does not declare:
`SendStreamingMessage` and `SubscribeToTask` give `-32004` when streaming is false or absent, the
four push notification methods give `-32003` when push notifications are false or absent, and
`GetExtendedAgentCard` gives `-32004` when the extended agent card is false or absent and `-32007`
when it is declared but none is configured. A request must also name, in its `A2A-Extensions`
header, every extension the card declares with `required` true, or it gives `-32008`; the header is
a comma-separated list of URIs and the spaces around a URI are ignored. These checks run before the
handler is called, so a refused call creates no task.

## The task store

`TaskStore` is a record of operations over `IO`: put a task, inserting it or replacing the task of
the same identifier; get a task by identifier; list a page of tasks through a `TaskFilter`; and
delete a task. A listing returns the matching tasks from the most recently updated to the oldest,
the total number that match before paging and a `TaskPage` with a token for the next page, or the
empty text on the last page. The token is a cursor that names the last task of the previous page,
so a task written between two pages does not shift the second page. `TaskStoreError` reports a page
size outside 1 to 100 and a token the store did not issue.

`newMemoryTaskStore` holds its tasks in memory only. It implements the same interface over a
`TVar` of a map, which is enough for tests and for a single process; another store can keep the
same pagination elsewhere.

---

[Documentation map](../README.md#documentation)
