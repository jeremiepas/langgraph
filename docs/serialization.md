# Serialization

The serializer writes a value as a type tag and a payload of bytes and reads it back only for a
declared type. `LangGraph.Checkpoint.Serde.Base` holds the core the checkpoint layer already uses;
this change adds the richer encoding, the allowlist, the event hooks and the AES layer:

- `LangGraph.Checkpoint.Serde.JsonPlus`: the default serializer. It covers the value types of the
  Python `jsonplus` serializer and is the one to use for a graph.
- `LangGraph.Checkpoint.Serde.Allowlist`: collects the type tags reachable from a state record and
  its channels and builds a serializer allowlist from them.
- `LangGraph.Checkpoint.Serde.Encrypted`: the AES-GCM serializer.
- `LangGraph.Checkpoint.Serde.EventHooks`: the listener registry and the events a read emits.

## The typed serializer

`dumpsTyped` writes a value as a `TypedValue`: the tag of its type and its payload. `loadsTyped`
reads a `TypedValue` at the type the caller asks for, and only at that type. A `ByteString` is
written under the reserved `bytes` tag and read back unchanged; `Nothing` is written under the
reserved `null` tag with an empty payload.

The default instances cover booleans, integers, floating-point numbers, text, bytes, lists, maps,
sets, sequences, tuples, dates, times, time zones, UUIDs, decimal numbers, records and enums. A
value written and read back at the same type is equal to the original, including a map whose keys
are tuples and a record whose fields are themselves records.

A tag the serializer does not recognize is an error and never a fallback. An unknown wire encoding
is an `UnknownEncoding`, an unknown type tag is an `UnknownTypeTag`, and a payload that cannot be
decoded is a `DecodeFailed` that carries the tag and a short reason. A truncated payload, a field of
the wrong type or a record whose constructor rejects its fields yields no partial value and no raw
payload.

## Declaring a state type

A caller makes its own state type serializable by defining a `SerdeType` instance: a stable tag, an
encoder and a decoder, and the tags its fields reach. Writing needs no further registration; reading
also needs the tag in the serializer allowlist. A declaration exposes its field tags through
`serdeTags` so the allowlist can collect them.

## The allowlist

The serializer decodes only types declared for the graph. Its `SerdeConfig` carries the set of tags
a read may decode; a tag outside the set is a `BlockedType` and the payload is never used to
construct a value. The built-in safe tags (`null`, `bytes` and the primitive value tags) are always
allowed, and `withAllowedTags` adds the graph's own tags.

`collectSerdeTags` walks a state record and the value and update types of its channels, recursing
through `Maybe`, lists, sequences, sets, maps and tuples. It includes the tag of each record or enum
it meets and stops at `Any` and literal types. `buildSerdeAllowlist` unions the collected tags with
the built-in safe tags and returns a `SerdeConfig` that can be used directly as an allowlist.

## Event hooks

`LangGraph.Checkpoint.Serde.EventHooks` holds a registry of listeners. Registering a listener returns
an action that unregisters it. Every allowlist decision emits one `SerdeEvent` with a
`SerdeEventKind`, a module and a name, and, for a method decision, the method name: `TypeBlocked` for
a tag outside the allowlist, `TypeUnregistered` for a declared tag outside the graph allowlist, and
`MethodBlocked` for a refused method. A type in the built-in safe set or in the allowlist emits no
event. The IO-facing `Serde` record and `loadsTypedIO` emit the events the pure decoder returns. A
listener that throws is caught and written to standard error; the other listeners still receive the
event and the read returns its normal result.

## Encryption

`LangGraph.Checkpoint.Serde.Encrypted` implements the encrypted serializer with AES in GCM mode,
named `aes`. The cipher is built by `newAesCipher` from an `AESKey`: `mkAESKey` builds a key from an
explicit argument and `aesCipherFromEnv` from the `LANGGRAPH_AES_KEY` environment variable. A key
must be 16, 24 or 32 bytes long; a missing or wrong-length key is a `SerdeConfigError` before any
value is written.

`encryptedDumpsTyped` writes the inner type tag followed by `+aes` and a payload of a 12-byte nonce,
a 16-byte authentication tag and the ciphertext. `encryptedLoadsTyped` reads it back, and a tag
without `+` is delegated to the inner serializer, so a plain value still reads. A value whose cipher
is unknown is an `UnsupportedCipher`, and a payload shorter than the 28-byte nonce and tag, a bad
authentication tag or altered ciphertext is a `DecryptionFailed`; no ciphertext, plaintext or default
value is returned on failure. `encryptedWithAllowlist` returns a new encrypted serializer that shares
the cipher and merges the tag into the inner allowlist, and the original keeps its old allowlist.

## Serialization to JSON

The checkpoint serializer in the section above writes a value as a type tag and a payload of bytes.
The modules of `LangChain.Core.Load` write a LangChain object as a JSON document that a Python
LangChain program reads back, and read such a document into a typed Haskell value. One rule keeps
the two worlds safe: on read, only the identifiers the caller declared are ever built, and every
secret comes from the caller rather than from the payload.

The change is six modules. `LangChain.Core.Load` re-exports the public names of the other five so a
caller can import one module; `LangChain.Core.Load.Serializable` holds the `LCSerializable`
declaration a type implements and the writer `toSerialized`, together with the `Loaded` value a
typed read recovers and the `LoadError` a refusal returns; `LangChain.Core.Load.Dump` holds the
`Dumpable` class and `dumps` that render a value as JSON text; `LangChain.Core.Load.Load` holds the
reader `loads` and `loadAs`, the `Registry` of allowed identifiers and the `LoadPolicy` that tunes a
read; `LangChain.Core.Load.Mapping` translates an old identifier to the current one before
construction; and `LangChain.Core.Load.Validation` holds the escaping that keeps a user dictionary
from being read as an object and the Jinja2 template refusal.

### The wire format

A serializable object is written as a JSON object with four keys. `lc` is the integer `1`, `type`
is the text `"constructor"`, `id` is the identifier as a list of text segments and `kwargs` is the
object of constructor arguments. The identifier is the type's namespace followed by its type name,
so a `Point` in the `["my", "app"]` namespace carries `["my", "app", "Point"]`.

A field is written when it is required, and when it is optional only if its value is truthy or
differs from the type's declared default; a field that holds a secret is written even though it is
optional. Each field named in the type's secret map is replaced by the marker
`{"lc": 1, "type": "secret", "id": [<secret id>]}`, whose text never contains the secret value. A
type that does not opt in, and any value that is neither such an object nor JSON itself, is written
as `{"lc": 1, "type": "not_implemented", "id": <identifier>, "repr": <text or null>}`, which is
never an error. A plain dictionary that looks like the object format — one that carries an `lc` key
or whose only key is `__lc_escaped__` — is wrapped as `{"__lc_escaped__": <the dictionary>}`, so it
survives a round trip as plain data and is never built into an object on read.

### Writing a value

`LangChain.Core.Load.Dump` carries the `Dumpable` class, with instances for the JSON `Value`, for
lists and maps, and for the primitives that make up a payload. `dumpd` writes a `Dumpable` to a
`Value` and `dumps` writes it to text; the text form takes a `DumpsOptions` that turns on
two-space or four-space pretty printing. `dumps` accepts no caller-supplied default encoder, so a
value that is neither JSON nor serializable always takes the `not_implemented` form and is never
replaced by a caller's fallback.

### Declaring a serializable type

A Haskell type takes part by implementing the `LCSerializable` declaration of
`LangChain.Core.Load.Serializable`. The declaration gives the identifier, the secret map, the extra
attributes that are added to the constructor arguments after the fields, the constructor arguments
the value writes, and a decoder that rebuilds the value from those arguments. `lcNamespace` supplies
the namespace every identifier of the type shares, and `toSerialized` returns the JSON object the
wire format expects. A type that implements only `lcId` writes the `not_implemented` form, so an
opt-out is the default and opting in is explicit.

A caller builds the identifiers a read may construct as a `Registry` from
`LangChain.Core.Load.Load`, either from the types it permits with `registryFromTypes`, or with
the ready-made `messagesRegistry` for the modern message types or `coreRegistry` for the ported core
types; an empty registry refuses every object.

### Reading with an allowlist

`LangChain.Core.Load.Load` reads a JSON document back with `loads`, and reads it at a specific type
with `loadAs`. The reader walks a constructor, a secret marker, a not-implemented object, a plain
dictionary, a list or a scalar, and builds an object only when its identifier is in the allowed
`Registry`. An identifier that is not declared is refused with a `LoadError` that names it, and the
reader never imports a name, resolves a path or returns the raw payload; the first segment of the
identifier must be a namespace in the allowed set, so a root identifier such as `["langchain"]` is
never built. Before construction the reader translates an old identifier to the current one with the
mapping table of `LangChain.Core.Load.Mapping`, and calls the caller's validator with the identifier
and the constructor arguments first, so a validator can refuse a payload before anything is built.

A read is a `LoadError` on any refusal. `LCIdentifierNotAllowed` names a refused identifier,
`LCTooDeep` reports a value nested more than `200` levels deep, `LCNotSerializable` reports a
not-implemented object the caller did not ask to ignore, and `LCJsonError` reports a document that is
not valid JSON. A caller tunes the read through a `LoadPolicy`: `withSecrets` supplies the map a
secret marker is resolved against, `withMaxDepth` changes the depth limit,
`withIgnoreUnserializableFields` turns a not-implemented object into `null`, and `withValidator`
supplies the check that runs before construction. `defaultPolicy` refuses a `template_format` of
`"jinja2"` and allows `"f-string"`; the `messagesPolicy` and `corePolicy` pair a ready-made registry
with those defaults.

### Secrets

A secret marker is resolved by looking its secret id up in the map `withSecrets` supplies; an id
that is absent becomes `null`. The reader reads a secret value from no payload, from no environment
and from no other source, so a marker with an id the caller did not pass is always `null`.

### Old identifiers and caller mappings

The mapping table of `LangChain.Core.Load.Mapping` translates the identifiers a caller might still
write — the messages, generations, agent actions and runnables this library ports — to the ones the
current instances declare: `serializableMapping`, `ogSerializableMapping`, `oldCoreNamespacesMapping`
and `jsSerializableMapping`, kept to the rows of the ported types. `resolveId` performs the
translation and `legacyIdsFor` inverts it, and `withMapping` adds a caller's own translation. An
entry is present only when the type is ported, so an identifier whose current type is not ported is
refused even with the most permissive registry.

---

[Documentation map](../README.md#documentation)
