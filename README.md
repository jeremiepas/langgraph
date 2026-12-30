# langgraph

[![CI](https://github.com/jeremiepas/langgraph/actions/workflows/ci.yml/badge.svg)](https://github.com/jeremiepas/langgraph/actions/workflows/ci.yml)
[![Hackage](https://img.shields.io/hackage/v/langgraph.svg)](https://hackage.haskell.org/package/langgraph)
[![hackage.avionix](https://img.shields.io/endpoint?url=https%3A%2F%2Fraw.githubusercontent.com%2Fjeremiepas%2Flanggraph%2Fbadges%2Fhackage-avionix.json)](https://hackage.avionix.space/package/langgraph)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

A port of the LangGraph agent graph engine, with agents served over A2A.

The library has three parts, each under its own module prefix:

- `LangGraph.*`: the graph engine. Channels hold the state of a run, nodes read and write them, the
  superstep loop runs the nodes step by step, and checkpoints let a run resume, replay or fork.
- `LangChain.Core.*`: the parts of `langchain-core` 1.8.6 the engine builds on: runnables, messages,
  chat models, tools, embeddings, callbacks and tracers.
- `Network.A2A.*`: version 1.0 of the [Agent2Agent](https://a2a-protocol.org) protocol over JSON-RPC.
  It does not depend on the graph engine.

The package was named `a2a-langgraph` up to version 0.1.1.0. Only the name of the package changed:
the modules are the same.

## Use it

Add the package to the `build-depends` of your cabal file:

```cabal
build-depends: langgraph ^>=0.1
```

## Example

Build a checkpoint, the record of the state of a graph at one step:

```haskell
{-# LANGUAGE OverloadedStrings #-}
import Data.Map.Strict qualified as Map
import Data.Time (getCurrentTime)
import LangGraph.Checkpoint.Base
import LangGraph.Checkpoint.Id (newCheckpointId)

newCheckpoint :: IO (Checkpoint String)
newCheckpoint = do
  checkpointId <- newCheckpointId Nothing
  checkpointTimestamp <- getCurrentTime
  pure Checkpoint
    { checkpointVersion = 1
    , checkpointId
    , checkpointTimestamp
    , checkpointValues = Map.fromList [("msg", "hello")]
    , checkpointChannelVersions = Map.fromList [("msg", VersionInt 1)]
    , checkpointVersionsSeen = Map.empty
    , checkpointUpdatedChannels = Just ["msg"]
    }
```

The identifier sorts by time, so a saver can list or find the latest checkpoint by comparing
identifiers alone.

## Documentation

Each page describes one layer: its modules, its types and how they are used. The Haddock
documentation of each module gives the exact signatures.

### The graph engine

| Page | What it covers |
| --- | --- |
| [Types and run configuration](https://github.com/jeremiepas/langgraph/blob/main/docs/types.md) | The value types of a run, stream modes, commands and sends, interrupts, retry and cache policies |
| [Channels](https://github.com/jeremiepas/langgraph/blob/main/docs/channels.md) | The state of a run: one channel per field, the channel kinds and their errors |
| [Nodes, branches and the functional API](https://github.com/jeremiepas/langgraph/blob/main/docs/nodes.md) | Nodes, channel reads and writes, conditional edges, tasks and entrypoints |
| [Task execution](https://github.com/jeremiepas/langgraph/blob/main/docs/task-execution.md) | Running the tasks of a step, the background executor, the scratchpad, managed values and graph validation |
| [The superstep loop](https://github.com/jeremiepas/langgraph/blob/main/docs/pregel-loop.md) | Planning, ticking and stopping a run, interrupts, state, history, subgraphs and replay |
| [Streaming a graph run](https://github.com/jeremiepas/langgraph/blob/main/docs/streaming.md) | Typed stream parts, protocol events, projections and back-pressure |
| [State graphs and the prebuilt agent](https://github.com/jeremiepas/langgraph/blob/main/docs/state-graph.md) | Declaring a typed state schema, building and compiling a `StateGraph`, message state, the runtime and the prebuilt tool-calling agent |
| [Checkpoints](https://github.com/jeremiepas/langgraph/blob/main/docs/checkpoints.md) | The checkpoint record, the saver interface, the in-memory and SQLite savers |
| [Checkpoint saver conformance](https://github.com/jeremiepas/langgraph/blob/main/docs/checkpoint-conformance.md) | A test suite and a validation report for any checkpoint saver |
| [Serialization](https://github.com/jeremiepas/langgraph/blob/main/docs/serialization.md) | The typed serializer of checkpoints, and the JSON form of LangChain objects |
| [Caches](https://github.com/jeremiepas/langgraph/blob/main/docs/caches.md) | The cache contract, the in-memory cache and the SQLite cache |
| [Long-term store](https://github.com/jeremiepas/langgraph/blob/main/docs/store.md) | JSON items by namespace and key, search, time to live, the in-memory and SQLite stores |

### The LangChain core

| Page | What it covers |
| --- | --- |
| [Runnables](https://github.com/jeremiepas/langgraph/blob/main/docs/runnables.md) | The runnable interface: invoke, batch, stream, combinators, retry and fallbacks |
| [Messages](https://github.com/jeremiepas/langgraph/blob/main/docs/messages.md) | Message types and their JSON form, tool calls, usage metadata, chunks and their merge |
| [Content blocks and translators](https://github.com/jeremiepas/langgraph/blob/main/docs/content-blocks.md) | The content blocks providers understand and the translators between their forms |
| [Chat models](https://github.com/jeremiepas/langgraph/blob/main/docs/chat-models.md) | Invoking and streaming a model, tool binding, structured output, caching and rate limits |
| [Tools](https://github.com/jeremiepas/langgraph/blob/main/docs/tools.md) | Describing a tool, running it on the arguments of a model, the OpenAI function form |
| [Embeddings and vector stores](https://github.com/jeremiepas/langgraph/blob/main/docs/embeddings.md) | The embedding model interface, fake models and the in-memory vector store |
| [Callbacks and run configuration](https://github.com/jeremiepas/langgraph/blob/main/docs/callbacks.md) | Callback handlers and managers, the run configuration, retry and listeners |
| [Tracers](https://github.com/jeremiepas/langgraph/blob/main/docs/tracers.md) | Recording a run, event streams and run logs |

### Agents over the network

| Page | What it covers |
| --- | --- |
| [Agent2Agent protocol](https://github.com/jeremiepas/langgraph/blob/main/docs/a2a.md) | The data model, the JSON-RPC binding, the task store, the client and the WAI server |

## Build and test

The compiler and cabal are pinned with [devenv](https://devenv.sh):

```bash
devenv shell -- lib-ci      # build, tests, cabal check, docs, and a build from the source tarball
devenv shell -- lib-test    # the tests only
```

Without devenv, a GHC listed in `tested-with` and `cabal test` are enough.

## Versions and releases

Versions follow the [Package Versioning Policy](https://pvp.haskell.org). Each release is a tag
`v<version>`, a GitHub release with the source tarball, and the same tarball on
[Hackage](https://hackage.haskell.org/package/langgraph). See [CHANGELOG.md](CHANGELOG.md).

## Contributing

Issues and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md). To report a
vulnerability, see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
