# Tools

The tool framework lets a caller describe a tool, run it against a model's arguments and convert it
to the form the OpenAI function-calling API expects. It ports `langchain_core.tools` and lives in
the modules under `LangChain.Core.Tools`, with the JSON-schema helpers under `LangChain.Core.Utils`:

- `LangChain.Core.Tools.Base`: the tool and its arguments, the response formats, the tool-run
  context, the result, the tool exception and the tool-error and validation-error policies.
- `LangChain.Core.Tools`: the umbrella that re-exports the core types plus the construction,
  invocation, rendering and conversion functions.
- The `LangChain.Core.Utils` modules: the JSON-schema resolver and the function-calling conversions.

## The tool and its schema

A tool carries a name, a description, an argument schema, a separate tool-call schema, a response
format, the injected arguments and the error policies, and a call that runs it. The model sees only
the `properties` of the argument schema, and the tool-call schema leaves out the arguments the model
does not supply. An `ArgSpec` declares an argument by name, JSON type, required flag and optional
description; `argsSchema` builds the object schema (a `title`, a `type` of `object`, a `properties`
object, a `required` list and the tool description) and titles each property with its argument name,
`toolArgs` exposes the `properties` object, and `toolCallSchema` exposes the schema minus the
injected arguments, falling back to the tool description when the schema has none. An `InjectedArg`
(whose marker covers the injected tool-call identifier `tool_call_id`) is never seen by the model, is
removed from every schema and is supplied by the caller; the callbacks `run_manager` and `callbacks`
are excluded from every declared schema too.

## Building and calling

A tool is built from a callable, a name, an optional description and an optional schema. The
description comes from the explicit description, then the schema description, and a tool with neither
fails. With a schema the tool is structured and accepts any number of arguments; without one it is
simple and accepts a single argument named `tool_input`. `simpleTool` and `structuredTool` build a
simple and a structured tool, `simpleToolFromFunction` and `structuredToolFromFunction` build them
from a callable, and `tool` and `toolWith` build either one, with `toolWith` taking an explicit schema
that wins over inference and an `infer_schema` flag that forces a simple tool. `invokeTool` runs a
tool from a text, an argument object or a tool call, validating the arguments against the schema
first; a simple tool accepts exactly one argument or fails, naming the tool and its arguments.

## Results, messages and response formats

The run reports a `ToolFailure`, a success or a handled tool error. In the `Content` format the
call's value is the message content; in `ContentAndArtifact` the call must return a pair whose first
element is the content and second the artifact, and a value that is not a pair fails, naming the
expected pair and the type returned. A call with an identifier becomes a `ToolMessage` carrying the
call identifier, the tool name, the content, the optional artifact and a status of success or error;
a call without an identifier returns its normalised content as a plain value. The normalisation keeps
text and a list of valid content blocks, materialises a tuple as a list and turns any other value
into its JSON text.

## Error handling

A tool applies its `handle_tool_error` policy to a `ToolException`: it re-raises the exception when
the policy is off, uses its message (or the fixed text `Tool execution error`) when the policy is
`true`, the given text when the policy is text, and a function's result when the policy is a
function. A handled tool error becomes an error tool message when the call has an identifier, and
every other exception propagates. The tool applies its `handle_validation_error` policy the same way
to a validation error raised while checking the arguments, returning `Tool input validation error`
when the policy is `true`, the given text or a function result otherwise, and marking the run as an
error; every other exception propagates. The policies are `ToolErrorRaise`, `ToolErrorMessage`,
`ToolErrorText` and `ToolErrorHandler`, and `ValidationErrorRaise`, `ValidationErrorDefault`,
`ValidationErrorText` and `ValidationErrorHandler`.

## Injected arguments and rendering

An injected argument is supplied by the caller through the tool run and is never taken from the model
arguments. When a tool declares the injected tool-call identifier, the run takes it from the call,
fails when the call is not a full tool call and overwrites any value the model supplied for it.
`renderTextDescription` renders a tool as `<name> - <description>`, and `renderTextDescriptionAndArgs`
appends `, args: <properties>`, where the schema is the tool's `properties` object.

## OpenAI conversion and JSON schema

`convertToOpenAIFunction` produces the OpenAI function with `name`, and `description` and `parameters`
when they exist: the parameters are the schema with its references inlined, its `definitions` or
`$defs` removed and its titles dropped except those describing a property, and with `strict` every
object of the parameters also sets `additionalProperties` to `false`; a tool without a schema gets a
single required string parameter named `__arg1`. `convertToOpenAITool` wraps the function as
`{"type": "function", "function": <function>}`, passes an already-formatted provider tool through
unchanged and turns a custom simple tool into `{"type": "custom", ...}`. `convertToJsonSchema` returns
the schema form, with the name as its `title` and the parameters merged at the top level.
`dereferenceRefs` resolves a schema's `$ref` values before it is sent to a provider: a pure reference
is inlined, a mixed reference merges the extra keys on top of the target, a cycle keeps only the
non-reference keys of the repeated reference, and an explicit skip list walks every key and inlines
every reference; a reference that cannot be resolved fails with `ReferenceMissing` or
`ReferenceNotFragment`.

---

[Documentation map](../README.md#documentation)
