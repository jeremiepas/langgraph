# Checkpoint saver conformance

`LangGraph.Checkpoint.Conformance` checks a checkpoint saver against the behaviour a LangGraph saver
must provide. It builds an hspec specification for a test tree and runs the same checks in a
validation run that returns a report, so a saver can be checked in CI and inspected from a program
without duplicating the checks.

## Example

Run the checkpoint conformance suite against the in-memory saver:

```haskell
{-# LANGUAGE OverloadedStrings #-}

import Data.Text (Text)
import LangGraph.Checkpoint.Base (CheckpointSaver, checkpointSerdeConfig)
import LangGraph.Checkpoint.Conformance (conformanceSpec)
import LangGraph.Checkpoint.Conformance.Initializer (checkpointerTest)
import LangGraph.Checkpoint.Memory (memoryCheckpointSaver, newMemorySaver)
import Test.Hspec (hspec)

main :: IO ()
main = hspec $ conformanceSpec $ checkpointerTest "InMemorySaver" newSaver
  where
    newSaver :: IO (CheckpointSaver Text)
    newSaver = memoryCheckpointSaver <$> newMemorySaver checkpointSerdeConfig
```

## Register a saver

A saver is described by a `CheckpointerTest`: a name, an action that creates a fresh saver, the
capabilities it declares, the capabilities to skip, and an optional lifespan. `checkpointerTest`
starts the registration, `declaring` adds capabilities and `skipping` leaves some out.
`withLifespan` installs a lifespan that starts before the first group of checks and ends after the
last. A registration that declares no capability set gets the five base capabilities, and one
without a lifespan gets one that does nothing.

The suite knows nine capabilities. The base five are `put`, `put_writes`, `get_tuple`, `list` and
`delete_thread`; the extended four are `delete_for_runs`, `copy_thread`, `prune` and
`delta_channel_history`. `Capabilities` names them, renders them back to the names the Python
LangGraph suite uses, and rejects any other name. Detection reports the declared capabilities as
detected and the others as missing; a missing capability or one that is skipped is reported as not
implemented and its checks are not run.

| Capability | Set | Checks |
| --- | --- | ---: |
| `put` | base | 17 |
| `put_writes` | base | 10 |
| `get_tuple` | base | 11 |
| `list` | base | 16 |
| `delete_thread` | base | 5 |
| `delete_for_runs` | extended | 7 |
| `copy_thread` | extended | 8 |
| `prune` | extended | 8 |
| `delta_channel_history` | extended | 10 |

The checks cover the stored checkpoint, its channel values and versions, its metadata, its
namespaces, its pending writes and its parent link; listing with filters, cursors and limits;
deleting a thread or a run; copying a thread; pruning with `keep_latest` or `delete`; and replaying
the channel history up to a checkpoint.

## Run the suite

`conformanceSpec` turns a registration into an hspec `Spec`. Each declared capability that is not
skipped gets one `describe` block and one fresh saver from the registration's action, so the checks
of a capability share a saver and no two capabilities share one. The lifespan starts once before
the first block and ends once after the last. A skipped capability has no block and creates no
saver. `conformanceSpecWith` runs the same suite with an explicit capability selection.

## Validate and report

`validate` runs the checks from a program. With no capability selection it considers all nine
capabilities; with a selection it runs only the selected ones. Either way the returned
`CapabilityReport` holds one `CapabilityResult` per capability, including entries that were not
detected, skipped or not selected; those entries create no saver and count as not implemented and
skipped. A result records whether the capability was detected, whether it passed, the number of
checks that passed, failed and skipped, and the failure messages.

`passedAllBase` and `passedAll` answer whether the five base capabilities passed and whether every
detected capability passed. `conformanceLevel` names one of four levels:

- `FULL`: every detected capability passed.
- `BASE+PARTIAL`: the five base capabilities passed, but a detected extended capability did not.
- `BASE`: at least one base capability passed, but the base set did not fully pass.
- `NONE`: nothing passed.

`renderReport` writes the text form: a base section, an extended section, one status per capability
(`passed`, `failed` with the number of failed checks, `skipped`, or `not implemented`) and the final
line `Result: <level> (<passed>/<detected>)`. `reportToJSON` writes the same values as JSON.

Progress can be reported while a run goes on. `quietProgress` writes nothing; `dotProgress` writes
`⊘ <name> (not implemented)` for a missing capability, one `.` per passing check and one `F` per
failing check, then a newline per capability; `verboseProgress` writes a line per check with `✓` or
`✗` and the check name, and indents the error of a failing check.

## Test data

`LangGraph.Checkpoint.Conformance.TestUtils` provides the builders the checks store:
`generateCheckpoint`, `generateConfig` and `generateMetadata`, plus `putTestCheckpoint` and
`putTestCheckpoints` for one or a grid of stored checkpoints and `buildDeltaChain` for the channel
history group. It also provides comparison helpers for a checkpoint and for a tuple; a failed
comparison names the field that differs, such as `channel_values` or `parent_config`.

The package's own test suite registers its in-memory saver as `InMemorySaver` and requires the
complete suite to pass: nine detected capabilities, all 92 checks passing and the conformance level
`FULL`.

---

[Documentation map](../README.md#documentation)
