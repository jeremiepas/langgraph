# Chat models

The chat-model layer turns messages into a chat message, streams the answer chunk by chunk,
caches repeated calls, rate-limits the provider, binds tools and parses structured output. It is a
port of the chat-model layer of `langchain-core`, following `langchain_core.language_models`,
`langchain_core.outputs`, `langchain_core.caches`, `langchain_core.globals` and
`langchain_core.rate_limiters`. It lives in fifteen modules under `LangChain.Core`:

- `LangChain.Core.Outputs.Generation`: the `Generation` with its text, generation info and type
  marker, the `GenerationChunk`, `mergeGenerationInfo` and the `Semigroup` instance.
- `LangChain.Core.Outputs.ChatGeneration`: the `ChatGeneration`, the `chatGeneration` smart
  constructor, the `ChatGenerationChunk`, `addChatGenerationChunk` and `mergeChatGenerationChunks`.
- `LangChain.Core.Outputs.ChatResult`: the `ChatResult` and the `GenerationValue` sum.
- `LangChain.Core.Outputs.LLMResult`: the `LLMResult` and `flattenLLMResult`.
- `LangChain.Core.Outputs.RunInfo`: the `RunInfo` and `runInfoRunId`.
- `LangChain.Core.Outputs`: the umbrella that re-exports the five output modules.
- `LangChain.Core.LanguageModels.Base`: the `BaseLanguageModel`, `defaultBufferOptions` and token
  counting.
- `LangChain.Core.LanguageModels.ChatModels`: the `ModelInput`, `CallOptions`, `GenerateRequest`
  and `ChatModel` records, `defaultChatModel`, `simpleChatModel` and `newChatModel`, invoking,
  batching, streaming, the callbacks, the streaming switch, the output version and tool binding.
- `LangChain.Core.LanguageModels.Structured`: `withStructuredOutput`, the `StructuredRaw` result
  and the tool-call strategy.
- `LangChain.Core.LanguageModels.ModelProfile`: the `ModelProfile` map, its declared keys, the
  typed accessors and the unknown-key warning.
- `LangChain.Core.LanguageModels.Fake`: the fake chat models for tests.
- `LangChain.Core.LanguageModels`: the umbrella that re-exports `Base`, `ChatModels`, `Structured`,
  `ModelProfile` and `Fake`.
- `LangChain.Core.Caches`: the `Cache` record, `CacheSetting`, `CacheError` and the in-memory cache.
- `LangChain.Core.Globals`: the process-wide cache, verbose and debug settings.
- `LangChain.Core.RateLimiters`: the `RateLimiter`, `MonotonicClock`, `systemClock`,
  `RateLimiterOptions` and the in-memory token bucket.

## A model and its input

A `ChatModel` is defined by one required generation operation and one optional stream operation.
It also carries the text name of its type, a map of identifying parameters and the settings a call
reads: the cache setting, an optional rate limiter, the streaming switch, the output version and an
optional model profile. `defaultChatModel` fills the defaults and `simpleChatModel` builds a model
from operations; `newChatModel` reads `LC_OUTPUT_VERSION` and emits the profile warning. A model
without a stream operation stays usable: streaming reports that it is unavailable and falls back to
one chunk built from the generated result.

`ModelInput` is a text, a list of messages or a list of message-like values; a text becomes one
human message. `CallOptions` carries the run configuration, the stop words, the call parameters and
the call tools and tool choice, and `GenerateRequest` is the request the generation operation
receives.

## Invoking and batching

`invokeChatModel` runs one call and returns the first candidate message, and
`generatePromptChatModel` is the prompt-taking variant. `generateChatModel` runs the call: it
formats the messages, opens one run per prompt, calls `onChatModelStart`, calls the provider and
closes each run with `llmEnd`, then combines the provider outputs. `batchChatModel` runs one call
per input, keeps the input order, reports each run with a batch size of one and returns one message
per input. Stop words cut the output at the first occurrence of any of them. The library does not
compute token usage: the usage metadata of a returned message is the one the provider put there.

## Streaming

`streamChatModel` yields the message chunks of one input. When the model supplies a stream
operation and streaming is allowed, it yields one message chunk per model chunk, gives every chunk
an identifier, copies each chunk's generation info into the response metadata and reports every
chunk through `llmNewToken`. The identifier is the provider identifier when the provider assigns
one and one derived from the run otherwise. When the model marked no last chunk, the library
appends a final empty chunk marked as the last chunk. Without a stream operation, or when streaming
is disabled for the call, the streaming call yields exactly one chunk holding the result of the
non-streaming call. A stream that produced no chunk fails with `NoGenerationChunks`, a fallback
generation that is not an assistant message fails with `StreamChunkNotAssistant`, and a failure
during streaming reports the chunks received so far through `llmError` and is raised.

## Streaming switch

`StreamingSwitch` has three settings: always use the stream operation when the model has one, never
use it, and use it only when neither the call nor the model carries tools. `shouldStream` applies
the switch. A disabled streaming call is served by the generation operation, and an invocation uses
the stream operation only when the call asks for streaming and the switch allows it.

## Output version

The output version of message content is either the provider version or the standard version. With
the provider version the content stays as the provider wrote it. With the standard version every
generated message has its content replaced by its standard content blocks and its response
metadata records `output_version = v1`. In a streamed answer, a content block without an index
receives one that increases each time the block type changes. `outputVersionOf` resolves the
version of a model from `LC_OUTPUT_VERSION` when it is set and from the provider version otherwise.
`formatForTracing` converts a data image or file block to the OpenAI form and adds a `type` key to
a block that has a single key and no type.

## Callbacks

A call reports `onChatModelStart`, one `llmNewToken` per streamed chunk, `llmEnd` and `llmError`.
The start event carries a description of the model, the messages of each prompt, the invocation
parameters and the call options; the end event carries an `LLMResult` with one generation list per
prompt; the error event carries the failure and the generations received so far. Every run carries
the identifier and the parent identifier of the configuration, the tags and metadata of the
configuration and of the model, and its batch size is one. The messages reported at the start have
their data image and file blocks converted to the OpenAI form, and a block with a single key and no
type gains a `type` key.

## Binding tools

`bindTools` binds a list of tool definitions and a tool choice to a model and returns a model of
the same interface that passes both to the provider on every call. The bound tools and choice are
also part of the cache key, so calls bound to different tools never share a cached answer. A tool
definition is a tool, a JSON schema or a declared function in the sense of
`a2a-langgraph-core-tools`. The `ToolChoice` is
one of let the model choose, require any tool, require no tool, or require one named tool. Binding
changes neither the messages nor the result types. A model that does not implement binding raises
`BindToolsNotImplemented` and stays usable for calls without tools; asked for structured output,
it fails with `with_structured_output is not implemented for this model.`.

## Structured output

`withStructuredOutput` takes a JSON schema and options and returns a callable that asks the model
for a value matching the schema. It names three strategies: a tool call, JSON mode and JSON schema.
The base implementation implements the tool-call strategy by binding the schema as one tool and
requiring a tool call, and refuses a strategy the model does not offer with an error that names the
strategy. The options say whether the raw message is returned. Without it the result is the
argument object of the first tool call whose name is the schema name, and nothing when the model
made no such call; arguments that are not valid JSON fail the call. With it the result is a
`StructuredRaw` holding the raw message, the parsed value or nothing, and the parsing failure or
nothing. A refusal of the model fails the call with `ModelRefusalError` without the raw message and
appears as the parsing failure with it, even when a tool call is present. The JSON mode and JSON
schema strategies are refused unless the model lists them and supplies `chatModelStructuredCall`.
`chatModelRunnable` exposes the model as a runnable over `ModelInput`, and the structured wrapper is
built with `runnableLambda`.

## Result types

A `Generation` carries the text a model produces, its generation info and a type marker, and a
`GenerationChunk` is the same value for one chunk of a stream. A `ChatGeneration` is a generation
whose text is a chat message, and a `ChatGenerationChunk` holds a message chunk. A `ChatResult` is
one call's list of chat generations with optional provider output; an `LLMResult` is one list of
candidates per prompt with optional provider output, optional run infos and a flatten operation; a
`RunInfo` carries a run identifier. The text of a chat generation is the text of its message. Two
results compare equal by their generations and their provider output, ignoring run info.
`flattenLLMResult` produces one result per prompt and keeps token usage only on the first; the other
results have an empty token usage when there was a provider output. A batch's provider output is
the combination of the provider outputs of its prompts, and the default combination is an empty
object. `GenerationValue` is either a generation or a chat generation.

## Concatenating chunks

`mergeGenerationInfo` follows the merge rules of `a2a-langgraph-core-messages`: an absent key is
taken from the other side, two texts concatenate, two integers add and any other key takes the
right value. Two generation chunks concatenate their texts and merge their generation info, and two
chat generation chunks concatenate their messages the same way. `mergeChatGenerationChunks` gives
nothing for an empty list, the chunk itself for one and the left-to-right concatenation for many.

## Token counting

`getNumTokens` counts a text by the length of its token identifier list, and
`getNumTokensFromMessages` sums the buffered form of each message; tool schemas are accepted and
ignored. Both use the token encoder the caller supplies. With no encoder, counting fails with
`No token encoder is configured for this model.` because the Python fallback uses the GPT-2
tokenizer of `transformers`, which is not a dependency of the library.

## Caching

A `Cache` looks a response up by a prompt text and a model-configuration text, updates the
generations for that pair and clears its entries; a miss answers nothing. `newInMemoryCache` starts
empty, accepts an optional maximum number of entries, fails with `maxsize must be greater than 0`
for a maximum of zero or less and removes the oldest insertion when a write would exceed the
maximum. A write of an existing pair replaces its value without moving it, and a write of a new
pair appends it. `CacheSetting` is one of disabled, the global cache, the global setting when
unset, or a cache the caller supplied. A call looks its response up before calling the model and
writes the generated candidates back after a successful call. A setting of the global cache with
no global cache fails with an error saying the call was asked to cache but found no cache. The key
is the JSON dump of the messages with their identifiers removed and the model-configuration text of
the sorted invocation parameters, without the rate limiter and the other non-serializable settings.
A cache hit sets the total token cost to zero and consumes no rate-limiter token. A cached plain
generation becomes a chat generation whose message holds its text.

## Global settings

`LangChain.Core.Globals` keeps one process-wide response cache, one verbose flag and one debug
flag. `setLlmCache` and `getLlmCache` read and write the cache; setting it to nothing disables the
global cache. `setVerbose` and `getVerbose`, and `setDebug` and `getDebug`, do the same for the two
flags.

## Rate limiter

A `RateLimiter` has an acquire operation that takes a blocking flag and answers whether a token was
taken. `newInMemoryRateLimiter` and `newInMemoryRateLimiterWith` build a token bucket from
`RateLimiterOptions`: it starts empty, adds `requests_per_second` tokens per second, caps the
bucket at `max_bucket_size`, which must be at least one token, and consumes one token per request.
The bucket starts counting at the first acquire, so a fresh limiter does not start full. A
non-blocking acquire answers at once; a blocking acquire waits and retries every
`check_every_n_seconds` until a token is available. The bucket is safe to use from several threads
and reads time from a `MonotonicClock`; `systemClock` is the real one. A model call acquires one
token after the cache lookup and before calling the model, so a cache hit consumes no token.

## Model profile

A model may carry a `ModelProfile`, a map of optional capabilities: the model name, status, release
and update dates and open-weight flag; the maximum input and output tokens; the text, image, PDF,
audio and video inputs and outputs; the support of an image or a PDF in a tool message; tool
calling, tool choice and structured tool-call streaming; reasoning output, its effort levels and
default effort; mid-conversation system messages and tools; structured output; attachments; and the
temperature parameter. Every field is optional, and a key the library does not declare is kept as
data. `modelProfileUnknownKeys` lists the unrecognised keys and `modelProfileWarning` writes one
warning that names them in sorted order and says to consider upgrading langchain-core; a profile
with only declared keys, or an empty profile, warns nothing. The `profile*` accessors read the
typed fields.

## Fake models

`LangChain.Core.LanguageModels.Fake` provides the fake chat models. A fake model consumes a list of
responses in order and wraps back to the first after the last. It accepts an optional delay before
each streamed piece and an optional index of a streamed piece at which the call fails; the failure
is raised after the pieces before that index were delivered. The streaming fake splits a response
into pieces and marks the
last piece as the last chunk. The fake models need no network, provider client or tokenizer.

## Chat model streaming

The `LangChain.Core.LanguageModels.Stream` module provides an event-driven streaming
model for chat interactions. It defines the event types, finish fields, the
stream handling logic, compatibility bridging, and gateway configuration
support. The API is designed to emulate the behaviour of the upstream
Python library while maintaining type safety and a consistent public
interface.

*Modules and main concepts*:
- `LangChain.Core.LanguageModels.Stream.Types`: defines `StreamEvent` and event
  payloads.
- `LangChain.Core.LanguageModels.Stream.Finish`: defines finish-related
  structures and normalisation logic.
- `LangChain.Core.LanguageModels.Stream`: re-exports submodules and
  exposes the top‑level streaming functionality.
- `LangChain.Core.LanguageModels.Stream.Bridge`: provides
  compatibility logic for providers that only expose a chunk stream.
- `LangChain.Core.LanguageModels.Stream.Gateway`: configures a request
  gateway, key resolution, and metadata handling.

### Example

```haskell
import LangChain.Core.LanguageModels.Stream (streamChatModelEvents)

manager <- newManager defaultManagerSettings
chatModel <- buildChatModel "gpt-4"
stream <- streamChatModelEvents manager chatModel input options
```

(An example with actual types omitted for brevity.)

---

[Documentation map](../README.md#documentation)
