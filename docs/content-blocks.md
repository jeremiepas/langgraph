# Content blocks and translators

The message layer stores a message's content as a text or an ordered list of blocks. The
content-blocks change adds the blocks the providers understand and the translators that map the
library's blocks to the JSON each provider's API expects. A block the message layer does not
interpret stays a non-standard block, so an unknown provider block survives a round trip. The change
lives in the modules under `LangChain.Core.Messages.Content`:

- `LangChain.Core.Messages.Content`: the block sum and its text and non-standard arms, the
  text-block, citation and annotation records, the block index, and the JSON form the
  readers and writers use.
- `LangChain.Core.Messages.Content.Translate`: the translator interface that maps a block to and
  from a provider's JSON form.
- `LangChain.Core.Messages.Content.Registry`: the translator registry that holds one translator per
  provider, keyed by the provider's name.
- `LangChain.Core.Messages.Content.Normalize`: the normalisation of a message's content blocks.
- `LangChain.Core.Messages.Content.OpenAI`: the OpenAI translator.
- `LangChain.Core.Messages.Content.Anthropic`: the Anthropic translator.
- `LangChain.Core.Messages.Content.Bedrock`: the Bedrock translator.
- `LangChain.Core.Messages.Content.BedrockConverse`: the Bedrock Converse translator.
- `LangChain.Core.Messages.Content.GoogleGenAI`: the Google GenAI translator.
- `LangChain.Core.Messages.Content.GoogleVertexAI`: the Google Vertex AI translator.
- `LangChain.Core.Messages.Content.Groq`: the Groq translator.
- `LangChain.Core.Messages.Content.LangChainV0`: the LangChain v0 translator.

## The block sum and its arms

The `ContentBlock` sum in `LangChain.Core.Messages.Content` has the text and the non-standard arms
the message layer needs. A block the message layer does not interpret stays a non-standard block, so
an unknown provider block survives a round trip. The provider translators recognise the arms of a
message by the `type` marker a block's JSON carries: an image block, an image URL block, a thinking
or reasoning block, and a tool-call block. Each translator reads and writes the fields its provider's
JSON needs from and to a non-standard block.

## Block factories and the data-block predicate

A text block is built from its text and its optional annotations, identifier and index by the `TextBlock`
constructor and the `TextContentBlock` fields, and its JSON writer `contentBlockToValue` marks it with
`type` `text`. A block is read back with `contentBlockFromValue`, which keeps a bare string or a
`text` object as a text block and every other value as a non-standard block. The list-level readers
and writers `blocksFromValue` and `blocksToValue` read and write a content list the same way.

A reasoning block is built by `reasoningContentBlock` in `LangChain.Core.Messages.Utils`: it holds
the thinking text and marks it with `type` `reasoning`. The message layer adds it to the fallback
parse from `additional_kwargs["reasoning_content"]` when the content does not already carry a
reasoning block.

`isDataBlock` reports whether a block's JSON object carries data, so a caller can tell a known data
block from one the layer keeps as data. It is defined in `LangChain.Core.LanguageModels.ChatModels`
over a block's JSON fields, not over a `ContentBlock`, and it is used when the layer formats blocks
for tracing.

## The translator interface and the registry

`LangChain.Core.Messages.Content.Translate` defines the translator that maps the library's blocks to
and from a provider's JSON form. A translator reads a block through the block's JSON writer and writes
it through the block's JSON reader, and it recognises its own blocks by their `type` marker, so a
block the translator does not recognise stays non-standard. The `TranslatorRegistry` holds one
translator per provider, keyed by the provider's name, and a caller asks the registry for a provider
to get its translator.

## The OpenAI translator

`LangChain.Core.Messages.Content.OpenAI` maps the library's blocks to the OpenAI message content
form. Its blocks are an image block and a tool-call block: the text block carries the text, the
annotations and the metadata, the image block carries an image URL and its optional `detail` level,
and the tool-call block carries the tool name, the JSON argument object, the `id` and the `type`
marker.

## The Anthropic translator

`LangChain.Core.Messages.Content.Anthropic` maps the library's blocks to the Anthropic message
content form. Its blocks are a thinking block and a tool-use block: the text block carries the text,
the annotations and the metadata, the thinking block carries the thinking text with the `thinking`
marker, and the tool-use block carries the tool name, the JSON argument object, the `id` and the
`type` marker.

## The Bedrock translator

`LangChain.Core.Messages.Content.Bedrock` maps the library's blocks to the Bedrock message content
form. Its blocks are a text block and a thinking block: the text block carries the text, the
annotations and the metadata, and the thinking block carries the thinking text with the Bedrock
thinking marker.

## The Bedrock Converse translator

`LangChain.Core.Messages.Content.BedrockConverse` maps the library's blocks to the Bedrock Converse
message content form. It handles the same arms the Bedrock translator uses, rewritten for the
Converse request shape, which nests the thinking and tool-use blocks under their own objects.

## The Google GenAI translator

`LangChain.Core.Messages.Content.GoogleGenAI` maps the library's blocks to the Google GenAI message
content form. Its blocks are a thinking block and a tool-calling block: the text block carries the
text, the annotations and the metadata, the thinking block carries the thinking text, and the
tool-calling block carries the tool declarations the model is asked to call.

## The Google Vertex AI translator

`LangChain.Core.Messages.Content.GoogleVertexAI` maps the library's blocks to the Google Vertex AI
message content form. It handles the same arms the Google GenAI translator does, rewritten for the
Vertex AI request shape.

## The Groq translator

`LangChain.Core.Messages.Content.Groq` maps the library's blocks to the Groq message content form.
It handles the same arms the Anthropic translator does, rewritten for the Groq request shape.

## The LangChain v0 translator

`LangChain.Core.Messages.Content.LangChainV0` maps the library's blocks to the LangChain v0 message
form, the format the message layer used before the content blocks. Its blocks are the text block and
the reasoning block, so a message without the provider arms still converts.

## Normalising content blocks

`LangChain.Core.Messages.Content.Normalize` normalises a message's content blocks. It reads the
content as its JSON value and rewrites the legacy data blocks into standard blocks, so a message
read from the old format converts to the new one.

---

[Documentation map](../README.md#documentation)
