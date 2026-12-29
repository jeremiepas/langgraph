# Long-term store

The store keeps JSON objects by namespace and key, separately from the checkpoint layer, and lives in
six modules:

- `LangGraph.Store.Base`: the item and search result, the namespace rules, the operation types, the
  `Store` record and its get, search, put, delete and listing wrappers.
- `LangGraph.Store.Base.Embed`: the embedding function, cosine similarity and the index paths that
  turn a value into texts.
- `LangGraph.Store.Filter`: the filter language.
- `LangGraph.Store.Memory`: the in-memory store.
- `LangGraph.Store.Sqlite`: the SQLite store, its set-up, its TTL sweep and its background sweeper.
- `LangGraph.Store.Sqlite.Schema`: the migrations, the namespace predicates and the SQL form of a
  filter.

## Items and namespaces

An `Item` has a namespace path, a key unique inside that namespace, a value that is a JSON object, a
creation time and an update time. A read returns the same namespace, key and value that were written.
A `SearchItem` carries the same five fields plus an optional score; the score is absent from a result
produced without a query.

A namespace is a list of labels. Every operation rejects a label that is empty, contains a period or
contains a NUL. A put also rejects an empty namespace and a namespace whose first label is
`langgraph`; a get, a search, a delete and a listing accept it in any position, and a search or a
listing accepts the empty prefix. A listing pattern accepts `*` as a wildcard that matches
exactly one label. `validateLabels`, `validatePutTarget` and `validateOp` enforce these rules and
report a `StoreError`. A batch validates the namespace of every operation before it executes any of
them, so a batch that holds one invalid operation changes nothing.

## Reading and writing

A get returns the item stored at a namespace and key, or nothing when no item is stored there. A key
is visible only inside its own namespace. A put inserts or replaces the item at a namespace and key,
so a second put at the same place replaces the value; a delete removes the item and every vector
stored for it.

The store interface accepts a list of get, search, list-namespaces and put operations and returns one
result per operation at the same position: a get gives an item or nothing, a search and a listing
give a list, and a put gives nothing. When two puts of one batch address the same namespace and key,
the last one wins. `storeGet`, `storeSearch`, `storePut`, `storeDelete` and `storeListNamespaces`
wrap the operations; `storeSupportsTTL` and `storeTTLConfig` report the time-to-live behaviour.

## Searching

A search returns the items whose namespace starts with the given prefix, comparing whole labels, so
the prefix `("a",)` matches `("a",)` and `("a", "b")` but not `("ab",)`. The empty prefix matches every
namespace. The search keeps only the items that match its filter, skips the first `offset` items and
holds at most `limit` items; the default limit is `10` and the default offset is `0`. The order is
stable, so concatenating pages of one size reproduces the full listing. With an index configuration
and a query the search ranks by score (see below); without a query the result has no score.

A filter maps a key to a value or to a map of operators, and an item matches when all its entries
match. A plain value compares equal to the item's value under that key, a nested map compares field
by field, and an array compares element by element with the same length. The operators are `$eq`,
`$ne`, `$gt`, `$gte`, `$lt` and `$lte`; the ordering operators compare numbers as floating-point
numbers, and an unknown operator fails with the filter error. `filterFromValue` builds a filter,
`matchesFilter` tests one, and `filterToSql` translates it for the SQLite store.

## Listing namespaces

A namespace listing returns the namespaces that hold at least one item, filtered by a prefix that
matches from the start and a suffix that matches from the end, both compared on whole labels, where
`*` matches exactly one label. `max_depth` truncates every result to that many labels and removes the
duplicates; without it the full paths are kept. The result is sorted, then the first `offset` items
are removed and at most `limit` are kept; the default limit is `100` and the default offset is `0`. An
empty store gives an empty list.

## Time to live

A store that supports time to live accepts a TTL in minutes on a put, either for one item or as a
default in its `TTLConfig`; an item without a TTL never expires. A store that does not support TTL
refuses an explicit TTL and leaves the item unchanged. On a read or a search that refreshes, the
expiry of a returned item that has a TTL moves to the current time plus its TTL in minutes;
refreshing is off unless the TTL configuration asks for it.

## Index, text paths and ranking

A store may be created with an `IndexConfig` carrying the number of dimensions of its vectors, an
embedding function that turns a list of texts into a list of vectors, and the field paths to index.
Without an index configuration semantic search is off, a query behaves like a search without a
query, and the `index` argument of a put is ignored. The default field is `$`, the whole value. The
embedding function is given one text per vector it returns, and the store fails when the number of
returned vectors differs from the number of texts.

An index path is split on periods and supports the array forms `[0]`, `[-1]` and `[*]`, the wildcard
`*` and the multi-field form `{field1,field2}`. It returns one text per match: a string, number or
boolean as its text form, a list or an object as compact JSON with its keys sorted, and nothing for a
null, a missing field or an invalid index. An empty path or `$` returns the whole value as one JSON
text. `tokenizePath` splits a path, `getTextAtPath` returns its texts, `ensureEmbeddings` checks the
vector count and `cosineSimilarity` scores two vectors.

With an index configuration and a query, a search embeds the query, compares it to the vectors of the
candidate items by cosine similarity, keeps the best score of each item, sorts the items by
descending score, applies the offset and the limit, and sets the score on each result. A put with the
index disabled stores no vector for the item, and a put that updates an indexed value replaces its
vectors. An empty query behaves like a search without a query.

## The in-memory store

`newMemoryStore` builds a `MemoryStore` that keeps its items and vectors in memory, keyed by namespace
and key, and loses them when the process exits. It answers get, put, delete, search and list
namespaces exactly like the interface, and it refuses time to live because it does not support it. In
a search with a query, an item without a vector fills the remaining room after the scored items and
carries no score. A new store is empty.

## The SQLite store

`sqliteSetup` creates the `store` table with the columns `prefix`, `key`, `value`, `created_at`,
`updated_at`, `expires_at` and `ttl_minutes`, a primary key on `prefix` and `key`, an index on
`prefix` and an index on `expires_at` where it is not null, and records the applied migrations in
`store_migrations`. With an index configuration it also creates `store_vectors` with `prefix`, `key`,
`field_name`, `embedding`, `created_at` and `updated_at`, a primary key on the first three, a cascade
delete from `store`, and records the applied vector migrations in `vector_migrations`. The set-up
runs before the first operation and does nothing on a second call.

The SQLite store scopes a search and a listing by whole namespace labels: the prefix `("foo",)`
matches `("foo",)` and `("foo", "child")` but not `("foobar",)`, `("foobar", "baz")` or `("foo2",)`.
Matching is case sensitive, and a label that contains a `LIKE` or `GLOB` metacharacter is matched
literally, so `("user_1",)` does not match `("userX1",)`. A listing suffix matches whole trailing
labels, so the suffix `("alice",)` does not match `("uid", "users", "malice")`, and `*` matches
exactly one label. An empty prefix matches every namespace.

The store writes an expiry time and the TTL in minutes for each item that has a TTL. `sqliteSweepTTL`
deletes the items whose expiry is in the past and returns how many it deleted. `startTTLSweeper`
starts a background sweeper that deletes expired items at an interval, `5` minutes by default, and
keeps running until `stopTTLSweeper` stops it; a store without a TTL configuration has no sweeper. A
read or a search with refresh enabled moves the expiry of the returned items that have a TTL to the
current time plus their TTL.

With an index configuration and a query, the SQLite store embeds the query, compares it to the
stored vectors by cosine similarity, keeps the best score of each item, sorts by descending score,
then applies the filter, the offset and the limit and sets the score on each result. It stores one
vector of 32-bit floats per indexed text, stores no vector for an item put with the index disabled,
and deletes the vectors of an item when the item is deleted. Only items that have at least one vector
appear in a search with a query.

---

[Documentation map](../README.md#documentation)
