# Messages

The message layer gives the library the values that chat models, tools and graphs exchange: the
message types and their JSON form, the tool calls and usage metadata a model returns, the chunks a
streaming model yields and the merge that turns chunks into a message, and the utilities that
convert, filter, merge and trim a conversation. It is a port of the message layer of
`langchain-core` 1.8.6, following `langchain_core.messages` and `langchain_core.utils`. It lives in
the modules under `LangChain.Core.Messages`:

- `LangChain.Core.Messages.Base`: the `Content` of a message, the `BaseMessage` record, the
  `{type, data}` JSON writer and reader, and the identifier helpers.
- `LangChain.Core.Messages.Human`: the human message and its chunk.
- `LangChain.Core.Messages.System`: the system message and its chunk.
- `LangChain.Core.Messages.AI`: the AI message and chunk, its tool calls, invalid tool calls and
  usage.
- `LangChain.Core.Messages.Tool`: the tool call, its chunk, the invalid tool call, the tool message
  and its chunk, and the tool parsers.
- `LangChain.Core.Messages.Chat`: the role-tagged chat message and its chunk.
- `LangChain.Core.Messages.Function`: the function message and its chunk.
- `LangChain.Core.Messages.Modifier`: the remove message.
- `LangChain.Core.Messages.Notification`: the agent-harness notification metadata.
- `LangChain.Core.Messages.Types`: the `Message` and `MessageChunk` sums, the `Role`, the
  `MessageStatus` and the generic accessors.
- `LangChain.Core.Messages.Merge`: the merge rules for nested data and lists.
- `LangChain.Core.Messages.Usage`: the usage metadata and the recursive integer operation.
- `LangChain.Core.Messages.Utils`: the conversion from input forms, the dictionary reader, the
  buffer string, the filters, the run merge, the trimming, the OpenAI format and the approximate
  token counter.

The umbrella `LangChain.Core.Messages` re-exports the modules and the reconciliation names the state
graph and the streaming layer switch on by import.

## The message record and its JSON form

Every message is a record with the fields of the Python `BaseMessage`: the content, the additional
data, the response metadata, the message type, an optional name and an optional identifier. The
additional data and the response metadata default to an empty object, and the identifier accepts a
number and stores it as text. The content is either a text or an ordered list of content blocks, and
it is readable as one text with `messageText`, which returns a text unchanged and joins the string
elements and the `text` of the `text` blocks of a list, ignoring every other block.

A message is written as a JSON object with a `type` key holding the message type and a `data` key
holding every field, and that object reads back into an equal message. `messageToJson` and
`messageFromJson` write and read that form, and `messageToObject` and `messagesToObject` write one
message or a list of messages to a value. A human message with content `Hi`, identifier `m1` and name
`bob` is, in that form,

```json
{"type": "human", "data": {"content": "Hi", "additional_kwargs": {}, "response_metadata": {}, "type": "human", "name": "bob", "id": "m1"}}
```

An identifier that is absent when a message is built is filled with one. `ensureId` generates a
version 4 UUID, and `lcAutoPrefix` and `lcIdPrefix` name the `lc_` and `lc_run-` prefixes an
identifier may carry, so a generated identifier starts with `lc_`.

## The message types and their names

The library provides the message types of the Python `human`, `system`, `ai`, `chat`, `function` and
`modifier` modules, each with the type name that identifies it in JSON: `human`, `system`, `ai`,
`chat`, `function` and `remove`. A chat message carries a required role, a function message a
required name, and a remove message the identifier of the message to remove, an empty content, and a
constructor that refuses a content. Each message type also has a chunk variant whose type name takes
the `MessageChunk` suffix, so a streaming model yields a `HumanMessageChunk`, an `AIMessageChunk` and
so on through the `SystemMessageChunk`, `ChatMessageChunk`, `FunctionMessageChunk` and
`ToolMessageChunk` variants.

`LangChain.Core.Messages.Types` holds the `Message` and `MessageChunk` sums that unify the types, the
`Role`, the `MessageStatus` of a tool message, and the generic accessors that read the identifier,
name, content, role, tool calls, tool-call identifier and status from any message. The role
constructors kept for callers are `Human`, `Assistant`, `System` and `Tool`.

## Tool calls on an AI message

A `ToolCall` is a tool name, a JSON argument object and an optional identifier, and its factory sets
the `type` marker to `tool_call`. An `InvalidToolCall` carries a name, raw argument text, an optional
identifier and an optional error text. An `AIMessage` holds a `tool_calls` list and an
`invalid_tool_calls` list. A tool call given as a plain object is completed with the `type` marker.

When an AI message carries no explicit tool calls but its additional data holds raw provider calls
under `additional_kwargs["tool_calls"]`, `defaultToolParser` reads the OpenAI `function` shape: a
call whose `function.arguments` is valid JSON becomes a tool call with the parsed argument object,
and a call whose arguments are not valid JSON becomes an invalid call that keeps the raw argument
text and no error text. `defaultToolChunkParser` applies the same split to a chunk.

## The tool message that answers a call

A `ToolMessage` answers a tool call. It carries the `tool_call_id` of the call it answers, a content,
an optional artifact that is not sent to the model, and a status of either `success` or `error` that
defaults to `success`; `ToolMessageChunk` carries the same fields for a stream. A content that is a
tuple becomes a list, a content that is neither text nor a list is converted to text, and a list
element that is neither text nor an object is converted to text. A call identifier given as a number
or a UUID is stored as text.

## Usage metadata

`UsageMetadata` is a record with the required `input_tokens`, `output_tokens` and `total_tokens`
counts and optional `input_token_details` and `output_token_details` objects. The input details hold
the `audio`, `cache_creation` and `cache_read` counts plus any provider-specific integer key, and the
output details hold the `audio` and `reasoning` counts plus any provider-specific integer key. The
details may omit any key and need not sum to the full count. The record has a JSON writer and reader,
so a provider answer such as `{"input_tokens": 350, "output_tokens": 240, "total_tokens": 590}` with
its detail objects reads into the three counts and the detail maps.

## Adding and subtracting usage

`addUsage` and `subtractUsage` combine two usages. Adding two absent usages gives zero for the three
required counts, and adding one absent usage to a present one returns the present usage unchanged.
Adding two present usages adds the three counts and recursively adds every matching integer in the
detail objects, keeping a key that only one side holds. Subtracting applies the same recursion with
`max(left - right, 0)`, so no count becomes negative.

`dictIntOp` implements the recursive operation. It accepts only integers and nested objects, keeps a
key that only one side holds, fails on any other value type, and fails when it goes deeper than its
maximum depth of 100 levels.

## Tool call chunks and their merge into a tool call

A `ToolCallChunk` is a record with an optional name, optional raw argument text, an optional
identifier and an optional index, and its factory sets the `type` marker to `tool_call_chunk`. An
`AIMessageChunk` holds a list of tool call chunks. When two chunks have the same index that is not
absent, adding them concatenates their text fields; a chunk without a matching index stays separate.

An AI message chunk parses each of its tool call chunks into a tool call: the raw arguments are read
as partial JSON into an object, a missing argument text becomes an empty object, and a chunk whose
arguments do not parse or do not give an object becomes an invalid tool call. A chunk whose
`chunk_position` is `last` is treated as the end of the stream, after which the chunks may be read as
complete tool calls.

## Adding message chunks

`addMessageChunk` adds two chunks of the same type, or one chunk and a list of chunks of that type,
and produces one chunk of that type. The contents merge with `mergeContent`: two texts concatenate; a
text followed by a list becomes a list that starts with the text; two lists merge element by element;
a list followed by a text appends the text to the list's last text element, or adds a new element
when the last element is not text; an empty text changes nothing. The additional data and the
response metadata merge with the dictionary rules.

A chat chunk refuses another chat chunk with a different role, a function chunk another function
chunk with a different name, and a tool chunk another tool chunk with a different call identifier. A
tool chunk also merges its artifact and has status `error` when either side is `error`. Adding a
value that is not a chunk fails with a type error.

## Adding AI message chunks

`addAIMessageChunks` adds AI message chunks. The content, additional data and response metadata merge
as for any chunk, and the tool call chunks merge with the list rules, so fragments with the same
index join. The usage metadata is the recursive sum of every chunk that has it.

The identifier is chosen by preference: a provider-assigned identifier that starts with neither
`lc_` nor `lc_run-` wins immediately, then an identifier that starts with `lc_run-`, then any other
identifier, and an absent identifier loses to any present one. The `chunk_position` is `last` when
any added chunk has it, and absent otherwise.

## The merge rules for nested data and lists

`mergeDicts` merges two objects. It adds a missing key from the right side, replaces a left null with
a non-null right value, ignores a right null, and fails when the two values have different types.
Two texts concatenate, with the special keys `index`, `id`, `output_version` and `model_provider`
preserved rather than concatenated: an `index` that starts with `lc_` is kept, and `id`,
`output_version` and `model_provider` are kept when both sides agree. Two objects merge recursively,
two lists merge with `mergeLists`, an equal value is kept, two different booleans fail, and two
integers add except that `index`, `created` and `timestamp` take the right value. Any other type
fails.

`mergeLists` treats an absent list as empty. An element that has an integer index, or a text index
that starts with `lc_`, merges into the earlier element with that index when their identifiers are
compatible, that is absent, empty or equal; every other element is appended. A non-standard element
merges its `value` into the earlier standard element as `extras`, or into the earlier non-standard
element as `value`.

`mergeObj` merges two single objects. It returns the present one when the other is absent, fails on
different types, concatenates two texts, merges two objects or two lists, returns two equal objects,
and otherwise fails.

## Converting input forms to messages

`toMessages`, `convertToMessage` and the `MessageLike` input type convert the accepted message-like
forms. A message passes through unchanged, a text becomes a human message, and a two-element sequence
becomes a message of the named role with the second element as content. An object is read from its
`role` key, or its `type` key when there is no role, and from its `content`, which defaults to empty.

The role names map to messages: `human` and `user` give a human message, `ai` and `assistant` an AI
message, `system` a system message, `developer` a system message with `__openai_role__` set to
`developer` in its additional data, `function` a function message, `tool` a tool message and `remove`
a remove message. An object in the serializable constructor envelope is read structurally and routed
by an allowlist of the message class names. An object tool call in the OpenAI `function` shape becomes
a tool call with its argument text parsed as JSON. An unknown role fails with an error naming the
accepted roles.

## Messages from dictionaries and a chunk to a message

A message is written to a dictionary as an object with a `type` key and a `data` key, and a list of
messages to a list of such objects. `messagesFromJson` reads a dictionary and dispatches on its
`type` over the six message types, the six chunk types and the remove message, and fails with an
error naming the unexpected type otherwise.

`messageChunkToMessage` converts a chunk to its message. A value that is not a chunk is returned
unchanged. Otherwise the result is the parent message type with the chunk's fields, without the
chunk's type and, for an AI chunk, without its tool call chunks and chunk position; the parsed tool
calls are kept.

## The buffer string of a conversation

`getBufferString` renders a list of messages as one text. In the default prefix form each message is
rendered as its role prefix, a colon, a space and its text, joined by a separator that defaults to a
newline. The prefixes default to `Human`, `AI`, `System`, `Function` and `Tool` and are configurable.
A chat message uses its own role as the prefix. An AI message with tool calls appends the text of its
tool calls after its text, and an AI message with a legacy function call and no tool calls appends
that function call. Any other message type fails with an error.

The XML form wraps each message in `<message type="role">content</message>`, escapes the text and the
attribute values, renders an AI message with tool calls as a nested `<content>` and one
`<tool_call>` per call, and abbreviates a call identifier longer than 64 characters to its first 64
characters followed by `...`. An unrecognised format fails naming the two supported formats.

## Filtering messages

`filterMessages` accepts include and exclude lists of names, types and identifiers, where a type is
either the type name or the message type itself. A message is excluded when it matches an exclude
name, type or identifier. With no include condition a message is included unless excluded; with an
include condition it is included only when it matches one.

The tool-call filter is either all or a list of call identifiers. All removes every AI message that
has tool calls and every tool message. A list removes the matching calls from an AI message, removes
the AI message when no call remains, removes the matching provider `tool_use` blocks from its
content, and removes the tool messages that answer those calls. Filtering does not change the input
messages.

## Merging consecutive messages of one type

`mergeMessageRuns` merges consecutive messages of the same type. A run of two or more messages of the
same type becomes one message, but a tool message is never merged with another tool message. When
both contents are non-empty texts, the separator, which defaults to a newline, is inserted between
them; when at least one content is a list, the merged content is a list. The response metadata of a
later message is cleared before merging, so the first message's response metadata is kept. Tool calls
are concatenated and the first message's identifier is kept. The input messages are not changed.

## Trimming messages to a token budget

`trimMessages` trims a conversation to a maximum token count. The token counter may be a function
over the whole list, a function over one message, a model that counts a list of messages, or the
shortcut `approximate`. The strategy is either `first`, which keeps the first messages within the
budget, or `last`, which keeps the last messages within the budget and is the default.

An `end_on` type or list of types drops every message after the last occurrence of that type under
`last`, and every message after the accepted prefix under `first`. A `start_on` type or list of types
drops every message before the first occurrence of that type under `last`. `include_system` keeps a
system message at index 0 under `last`. `allow_partial` splits the first message that does not fit,
keeping its first part under `first` and its last part under `last`, using a caller-supplied text
splitter that defaults to splitting on newlines. `start_on` and `include_system` are refused with
`first`. An unknown strategy or token counter shortcut fails with an error.

## Conversion to the OpenAI message format

`convertToOpenAIMessages` converts one message to one OpenAI message object and a sequence to a list
of them. The role is `assistant` for an AI message, `user` for a human message, `tool` for a tool
message, `function` for a function message, the chat role for a chat message, and for a system message
its `__openai_role__` when present and `system` otherwise. The name is copied when present.

An AI message's tool calls become `function` objects with the arguments written as JSON text. A tool
message's call identifier is copied, and a refusal in the additional data is copied. The identifier
is copied only when requested. The content follows `text_format` `string`, which keeps a text, joins
all-text blocks with a newline and otherwise keeps the blocks, or `block`, which wraps a text in one
text block. An empty content is an empty text under `string` and an empty list under `block`. An
unrecognised text format fails naming the two supported formats.

## The approximate token counter

`countTokensApproximately` approximates the token count of messages. For each message it counts the
characters of the content, the role and optionally the name, adds the text of an AI message's tool
calls when the content is not a list, adds a tool message's call identifier, divides by the
characters per token (4 by default) and rounds up, then adds the extra tokens per message (3 by
default). A list content counts text blocks by their `text`, an image block or an image URL block
costs a fixed number of tokens (85 by default) instead of its characters, and any other block counts
the text of its value. An empty list counts 0. When tools are given, their JSON schemas are counted
too.

When usage scaling is requested and every AI message names the same model provider, the count up to
the most recent AI message that has a total token count is scaled by that total over the approximate
count, clamped between 1.0 and 1.25. The result is a whole number.

## Notification metadata on a message

`NotificationMetadata` marks a message as added by the agent harness. `addNotificationMetadata`
returns a copy with the same identifier and content, sets `lc_source` in the additional data to the
source, and sets `lc_data` to a copy of the data when data is given. Marking removes an earlier
`lc_source` and `lc_data`.

`getNotificationMetadata` returns the source and a copy of the data when `lc_source` is text, leaves
out data that is not an object, and returns nothing when `lc_source` is absent or not text. The
metadata survives the dictionary round trip.

---

[Documentation map](../README.md#documentation)
