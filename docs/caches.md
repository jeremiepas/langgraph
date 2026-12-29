# Caches

The cache layer stores serialized values under a namespace and a key, in process memory or in a
SQLite file. It lives in three modules:

- `LangGraph.Cache.Base`: the namespace, full key, error and `Cache` contract.
- `LangGraph.Cache.Memory`: the in-memory cache.
- `LangGraph.Cache.Sqlite`: the SQLite cache.

## The cache contract

A `Namespace` is a list of text segments, and a `FullKey` pairs a `Namespace` with a text key. A
`Cache v` holds `cacheGet`, `cacheSet` and `cacheClear`, each returning an `Either CacheError`.

`cacheSet` takes an optional time to live in seconds; a write with no time to live never expires,
and a time to live of `n` seconds expires the entry `n` seconds after the write. `cacheGet` takes a
list of full keys and returns a map keyed by the full key that holds only the entries that exist and
have not expired; an empty list returns an empty map, and an expired entry is removed from the store
when the read finds it. `cacheClear` with no namespace removes every entry, and with a list of
namespaces removes only those namespaces.

A stored value is written through the configured serializer and read back through the same
serializer. A stored payload the serializer cannot decode is a `CacheDecodeError` that names the full
key and the serializer error; it is never silently dropped as if the key were absent.

## The in-memory cache

`newInMemoryCache` keeps its entries in process memory and is safe to use from several threads. Two
namespaces with the same key hold different values, and clearing one namespace leaves the other
untouched. Each value is written through the serializer at write time, so changing the caller's value
afterwards does not change the stored entry. A serializer that blocks the stored type makes the read
fail with its `BlockedType` error rather than return a value.

## The SQLite cache

`openSqliteCache` opens a cache in a file at a caller-supplied path, and `sqliteClose` closes it. It
creates the `cache` table when it opens a new file and stores each entry with its namespace, key,
expiry, encoding and serialized value. Closing the cache and opening a new one at the same path
returns the entries written before. The namespace is stored as a JSON array, so a segment that
contains a comma keeps its place. The get, set and clear operations have the same semantics as the
in-memory cache, including deleting an expired row during the read that finds it. A SQLite failure is
a `CacheBackendError`, and a stored value that does not decode is a `CacheDecodeError`; no exception
escapes the interface.

---

[Documentation map](../README.md#documentation)
