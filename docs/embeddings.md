# Embeddings and vector stores

The embedding layer ports the embedding and vector-store half of LangChain `core`: an embedding model
abstraction, two fake models for tests, the vector helpers the searches share and an in-memory
vector store that ranks stored documents by cosine similarity. The vector store is independent of the
long-term store above: it keeps one vector per identifier instead of JSON items per namespace. The
layer lives in six modules:

- `LangChain.Core.Embeddings`: the embedding model interface.
- `LangChain.Core.Embeddings.Fake`: two fake models for tests, one pseudo-random and one
  deterministic.
- `LangChain.Core.Embeddings.VectorStore`: the entry point that brings the layer under one import.
- `LangChain.Core.Embeddings.VectorStore.Types`: the document, the stored entry and the in-memory
  store record.
- `LangChain.Core.Embeddings.VectorStore.InMemory`: adding, getting, deleting and searching, and
  saving and loading the store.
- `LangChain.Core.Embeddings.VectorStore.Utils`: the row-wise cosine similarity of two matrices and
  the maximal marginal relevance selection.

## The embedding interface

An `Embeddings` model holds two operations, both in `IO`. `embedDocuments` takes a list of texts and
returns one vector per text, in the same order as the texts, and `embedQuery` takes one text and
returns a single vector, not a list of vectors. A vector is a list of `Double` whose length is the
dimension of the model, so a model of dimension 3 answers two texts with two vectors of 3 numbers and
a query with one vector of 3. The two operations may use different implementations for documents and
queries, so a query vector is not required to equal the vector of the same text embedded as a
document. A model returns exactly one vector per text it is given, and `embeddingFunction` presents
the document operation in the plain function form, a list of texts to a list of vectors.

## The fake models

Both fake models of `LangChain.Core.Embeddings.Fake` are for tests, and both are created from a
vector size: every vector they return holds exactly that many coordinates.

`fakeEmbeddingModel` draws a new pseudo-random vector on every call, so the same text is no promise
of the same vector on two calls. It answers a list of texts with one vector per text and a query with
one vector.

`deterministicEmbeddingModel` derives a seed from the text instead: the SHA-256 hash of the UTF-8
text, read as an unsigned big-endian integer, modulo 100,000,000. The same text gives the same vector
on every call, for a query and for a document alike, and two texts that differ give different
vectors. `deterministicSeed` is that derivation on its own.

## The in-memory store

`newInMemoryVectorStore` creates a store with an embedding model and keeps one `VectorEntry` per
identifier. An entry holds the identifier, the vector of its text, the document text and the metadata
object, and the store record exposes the model it was created with, so a search embeds its query with
that model's query operation. A `Document` is an identifier, a text and a metadata object; a metadata
object is a JSON value, and a document without one is stored with empty metadata.

## Adding documents, texts and metadata

`addDocuments` embeds the texts of all its documents in one call to the model, then stores the
entries and returns the identifiers in document order. Adding a document whose identifier already
exists replaces its entry rather than adding a second one.

An identifier list given to the add is used in document order and wins over the identifier each
document carries; an empty identifier list behaves like no list, and then the identifier of the
document is used, with a fresh random version 4 UUID for a document that carries none. A metadata
list holds one object per text, and a text without metadata is stored with empty metadata. Both
counts fail closed: when a non-empty identifier list has another length than the documents, or a
non-empty metadata list another length than the texts, or the model returns another number of vectors
than it was given texts, the operation fails with a `StoreError` — `StoreVectorCountMismatch` for the
vector count — and the store is unchanged.

`addTexts` takes bare texts with an optional metadata list and an optional identifier list and runs
the same rules, and `fromTexts` creates a store from texts: the smallest way to build one for a test.

## Getting and deleting by identifier

`getByIds` returns, for a list of identifiers, the documents that exist, in the order of the requested
identifiers and skipping the identifiers that do not exist. Each returned document carries the stored
identifier, text and metadata, and a repeated identifier returns its document again.

`deleteByIds` deletes every requested identifier that exists, ignores the identifiers that do not,
and leaves the store unchanged when no list is given or the list is empty.

## Similarity search

The four searches read the store and change nothing. `similaritySearch` and
`similaritySearchWithScore` take a query text, which the model's query operation embeds;
`similaritySearchByVector` and `similaritySearchWithScoreByVector` take a query vector and never call
the model, so they also work with a model whose query operation fails. Each search keeps the
documents its filter accepts, scores them by cosine similarity with the query vector, sorts by
descending score — documents with equal scores come in ascending identifier order — and returns the
first `k` documents. `k` defaults to 4: a search returns nothing when `k` is zero or when the store
is empty, and every document when `k` is larger than the number of documents.

`similaritySearchWithScore` pairs every returned document with its score, the cosine similarity
between the query vector and the document's vector. A score lies between -1 and 1, an identical text
scores 1, and the order and the scores are the same as those of the search without scores.

A filter is a predicate on a document with its identifier, text and metadata, and every search takes
one. It applies before the scores and before the `k`, so a document the filter refuses is never
scored or returned, and a filter that matches nothing returns nothing. With the texts `foo` and
`bar` added with the metadata objects whose `id` is 1 and 2, the filter that asks for `id` 1 returns
only `foo`.

Scoring goes through the row-wise cosine helper below, so it has its limits: a stored document whose
vector is all zeros scores 0, because the cosine of a zero vector is not a number, and a search whose
query vector is all zeros fails, because then every score is not a number.

## Maximal marginal relevance

`maxMarginalRelevanceSearch` and `maxMarginalRelevanceSearchByVector` trade relevance for diversity.
Both first take the best `min(fetch_k, matching documents)` candidates by similarity search with the
filter — the text form embeds its query first, the vector form never calls the model — then select at
most `k` of them with the maximal marginal relevance rule and return them in selection order, which
is not the score order. `k` defaults to 4, `fetch_k` to 20 and `lambda_mult` to 0.5. A search returns
every candidate when `k` is larger than the number of candidates, and nothing when `k` is zero or
negative. With the texts `foo`, `foo`, `fou` and `foy`, the first result for the query `foo` is
`foo` and the second is not the duplicate: the identical text adds nothing over what is already
selected, so a different text is more useful.

## The vector helpers

`LangChain.Core.Embeddings.VectorStore.Utils` holds the two pure helpers of the searches.

`cosineSimilarityMatrix` computes the row-wise cosine similarity of two matrices of equal width: `n`
rows against `k` rows give `n * k` scores, each the dot product of the two rows divided by the
product of their lengths. A score that is not finite becomes 0, and when every score is not a number,
as with a zero vector, the helper fails with `CosineAllNaN`; a width mismatch fails with
`CosineDimensionMismatch`. A matrix without rows gives a matrix with one empty row, and a finite
score lies between -1 and 1 and does not depend on the scale of the vectors.

`maximalMarginalRelevance` selects indices into a list of candidate vectors: the first is the
candidate with the highest cosine similarity to the query, and each next maximizes
`lambda_mult * similarity(query, candidate)` minus `(1 - lambda_mult)` times the similarity to the
closest document already selected, where equal scores pick the lowest index. It returns no indices
when `k` or the number of candidates is zero or negative, and every candidate when `k` exceeds the
candidate count. For the query `[1, 0]` against the candidates `[1, 0]`, `[1, 0]` and `[0, 1]`, the
selection with `lambda_mult` 0.1 is the indices `[0, 2, 1]`.

## Saving and loading

`dumpStore` writes a store to a JSON file: one object keyed by identifier, whose entries hold the
fields `id`, `vector`, `text` and `metadata` of the stored entries. It creates the parent
directories of the path when they are missing and writes the file pretty-printed with two spaces.
`loadStore` reads such a file back with a supplied embedding model and restores the identifiers,
vectors, texts and metadata without calling the model, so a store that is saved and loaded answers
the same searches with the same model. A file that does not parse, or that does not have the saved
shape, fails with a `StoreJsonError` or a `StoreLoadError`.

---

[Documentation map](../README.md#documentation)
