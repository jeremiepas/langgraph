# Channels

The channel layer holds the state of a graph run: one channel per field of the state, each collecting
the values a step writes to its field and applying them to the channel's current value. A channel
reports whether it changed, its current value, and the stored form that the checkpoint layer persists,
so a run can be resumed, replayed or forked. The channel layer is a port of the channels of `langgraph`,
following `langgraph/channels` and `langgraph/pregel`. It lives in twelve modules:

- `LangGraph.Channels.Base`: the `Channel` class, its three associated types and its operations, and
  the default availability, copy, consume and finish.
- `LangGraph.Channels`: the umbrella that re-exports the base class and the ten channel kinds.
- `LangGraph.Channels.LastValue`: the last-value channel and its after-finish variant.
- `LangGraph.Channels.Topic`: the topic channel that collects the values of a step.
- `LangGraph.Channels.BinaryOperatorAggregate`: the binary-operator aggregate channel.
- `LangGraph.Channels.EphemeralValue`: the ephemeral-value channel.
- `LangGraph.Channels.AnyValue`: the any-value channel.
- `LangGraph.Channels.UntrackedValue`: the untracked-value channel.
- `LangGraph.Channels.NamedBarrierValue`: the named-barrier value channel and its after-finish
  variant.
- `LangGraph.Channels.Delta`: the delta channel, its replay and its snapshot cadence.
- `LangGraph.Channels.Declare`: the declaration of the channels of a typed state.
- `LangGraph.Channels.Checkpoint`: building a checkpoint from channels and restoring channels from a
  checkpoint.

The channel errors, and the loop errors a channel or the loop raises, are in `LangGraph.Errors`, which
re-exports the shared `GraphError` of `LangGraph.Types` rather than defining a second error type.

## The channel interface

`Channel` is one class with three associated types: the value a channel reads, the update a step
writes, and the stored form that the checkpoint persists. Its operations are: `channelUpdate`, which
takes the sequence of all the writes a channel received in one step and returns whether the channel
changed; `channelRead`, which returns the current value; `channelAvailable`, which reports whether the
channel is available; `channelStored`, which takes the stored form; `channelRestore`, which restores a
channel from a stored form; `channelCopy`, which copies a channel; `channelConsume`, which consumes the
channel; and `channelFinish`, which finishes it. The order of the updates in the sequence is
arbitrary, and an empty sequence is always accepted. An update returns whether the channel changed and
reports an invalid update as an error. A read fails with an empty-channel error when the channel was
never updated or was cleared. The default stored form of an empty channel is absent, the default
consume and finish report no change, and restoring a channel from its stored form gives a channel with
the same value and the same configuration.

## The last-value channel

A last-value channel holds at most one value per step. An empty sequence leaves it unchanged, one
write stores that value, and more than one write in the same step fails with an invalid update error
whose message starts with `At key '<name>': Can receive only one value per step.` and carries the code
`INVALID_CONCURRENT_GRAPH_UPDATE`. A fresh channel is unavailable, and its stored form is its value, or
absent when empty. A copy of a channel holds an independent value: updating the copy leaves the original
unchanged.

## The last-value-after-finish channel

A last-value-after-finish channel holds a value but is available only after finish. An update stores
the last value and clears the finished flag. A read fails until finish is called, and fails again once
the value has been consumed. Finish sets the finished flag and reports a change only when a value is
present and the channel is not already finished. Consume reports a change and clears both the value and
the flag only when the channel is finished. The stored form is the pair of the value and the finished
flag, or absent when there is no value.

## The topic channel

A topic channel collects the values of a step. An update is a sequence of writes, each write a list of
values; the channel concatenates the writes, which flattens one level, so the writes `["a"]` and
`["b"]` contribute `a` and `b`, and the write `["c", "d"]` contributes `c` and `d`. Without
accumulation, an update replaces the previous step's values and reports a change when the previous
step's values were not empty; with accumulation, values are appended across steps. A read returns the
collected values as a fresh list and fails when there are none. An empty update clears a
non-accumulating channel and reports whether it cleared anything. The stored form is the list of
values.

## The binary-operator aggregate channel

A binary-operator aggregate channel folds each new value into the current value with a
caller-supplied operator. A channel restored from an absent stored form starts at the empty value of
its type when the type has one — `0` for an integer, `[]` for a list, `{}` for a map, a set for a set —
and is unavailable when the type has no empty value. When the type has no empty value, the first update
becomes the value instead of being folded. An empty sequence reports no change. An overwrite in the
sequence replaces the accumulated value, drops the writes before it and ignores the writes after it;
two overwrites in one step fail with an invalid update error whose message says `Can receive only one
Overwrite value per super-step.` and carries the code `INVALID_CONCURRENT_GRAPH_UPDATE`.

## The ephemeral-value channel

An ephemeral-value channel keeps the value of the step immediately preceding and clears it on the next
update. With the guard enabled, which is the default, more than one write in one step fails with an
invalid update error whose message names the guard; with the guard disabled, the last value of the
sequence is stored. An update with an empty sequence clears a present value and reports a change, and
reports no change when the channel is already empty. The stored form is the value, or absent.

## The any-value channel

An any-value channel stores the last value received and assumes that all values of one step are equal.
It accepts any number of values per step without a guard, storing the last one. An update with an empty
sequence clears a present value and reports a change, and reports no change when the channel is already
empty. It is unavailable before its first update, and its stored form is its value, or absent.

## The untracked-value channel

An untracked-value channel stores the last value received and is never checkpointed. With the guard
enabled, which is the default, more than one write in one step fails with an invalid update error whose
message names the guard; with the guard disabled, the last value is stored. Its stored form is always
absent, so a channel restored from a checkpoint is empty. An empty sequence reports no change.

## The named-barrier value channel

A named-barrier value channel waits for a set of named values before making the channel available. An
update records each value that belongs to the declared names and fails with an invalid update error
when a value is not one of the names, naming the key, the value and the names. A read returns the unit
value only when every name has been seen. Consume clears the seen names and reports a change only when
every name was seen. The stored form is the set of seen names. The after-finish variant becomes readable
only after finish, reports a change from finish only when every name was seen and the channel was not
already finished, and clears both the names and the finished flag on consume; its stored form is the pair
of the seen names and the finished flag.

## The delta channel

A delta channel stores only a marker in checkpoints and rebuilds its value by replaying writes through
a caller-supplied reducer. The reducer receives the current value and the whole batch of one step's
writes in a single call. A channel restored from an absent stored form or from `Nothing` starts at the
empty value of its value type; a snapshot blob restores its value, and a plain value is used as-is. An
update calls the reducer with the current value and the list of writes, replaces the value with a single
overwrite in the batch, fails with an invalid update error when two overwrites are in one batch, and
reports no change on an empty sequence. The stored form is always absent; a snapshot is written by the
checkpoint builder, not by the channel. The snapshot frequency defaults to `100`, and a frequency that
is not positive is rejected.

## Delta snapshot cadence and counters

Which delta channels need a snapshot is decided from two counters per channel: the number of updates
since the last snapshot and the number of supersteps since the last snapshot. A delta channel
snapshots when either its update counter reaches its snapshot frequency or its superstep counter
reaches `5000`. A channel that has no channel version was never written on the branch and must not
snapshot. The counters advance by one superstep for every delta channel of the checkpoint and by one
update for each channel the step wrote, and are reset to `(0, 0)` for each channel that snapshots. A
delta channel that a step's writes set with an overwrite is added to the snapshot set, as is a delta
channel touched by the pending writes of a checkpoint that a new branch starts from.

## Channel errors and error codes

Channel failures are reported as typed errors, following `ErrorCode`, `create_error_message` and
`InvalidUpdateError` of `langgraph/errors.py`, and the empty-channel error that the same file
re-exports. The error codes are the five Python values `GRAPH_RECURSION_LIMIT`,
`INVALID_CONCURRENT_GRAPH_UPDATE`, `INVALID_GRAPH_NODE_RETURN_VALUE`, `MULTIPLE_SUBGRAPHS` and
`INVALID_CHAT_HISTORY`. An invalid update carries a message; when the message is built from a code it
ends with a line of the form
`For troubleshooting, visit: https://docs.langchain.com/oss/python/langgraph/errors/<CODE>`. An empty
channel is reported as its own error value, distinct from an invalid update, so a caller can tell
"never written" from "written wrongly".

## Errors raised by the loop

`LangGraph.Errors` provides the other error values of `langgraph/errors.py` that a channel or the loop
raises, as one Haskell error type that wraps the shared `GraphError` of `LangGraph.Types` and re-exports
it rather than defining a second recursion, interrupt, timeout or invalid-update error. The additional
cases are: an empty input; a drained run with its reason, whose message is `Graph drained: <reason>`; a
task that the executor cannot find; an unknown interrupt with a match reason (`not_pending`, `empty_map`
or `ambiguous`), the interrupt identifiers of the answer and the identifiers still pending; a command
addressed to a parent graph; a node cancelled because its body cancelled itself, carrying the node name;
and a channel that cannot restore its stored form, carrying the channel name and the serializer error.
The `NodeError` value of the same file carries the failed node's name and its exception, for an error
handler that receives it.

## Empty checkpoint and checkpoint built from channels

A checkpoint can be built from live channels. An empty checkpoint has format version `4`, a time-sorting
identifier generated with clock sequence `-2`, the current time, and empty channel values, channel
versions and versions seen. A checkpoint built from channels keeps the previous channel versions, takes
each channel's stored form and omits the absent ones, writes a delta snapshot for every delta channel in
the snapshot set, bumps the version of a snapshotted channel whose version has not moved since the last
stored checkpoint, carries the updated channel names sorted, and uses the given identifier or a
time-sorting one built with the step as clock sequence. A copy has the same checkpoint fields; because
Haskell values are immutable, the copy can be changed without affecting the original. The exit-mode task
identifier embeds the zero-padded superstep in the first group of a valid identifier, and the late
variant starts with `ffffffff` and embeds the superstep in its second and third groups.

## Snapshot bumps and versions seen

Versions seen is kept consistent when a snapshot bumps a channel without a write. When a snapshot-only
bump advances a channel from an old version to a new one, every node that had seen the old version is
recorded as having seen the new one, so the bump does not re-fire `interrupt_before` or rerun
subscribers. The library keeps, under the reserved versions-seen key, the new version and the version
the node really read, and can return the versions seen as the nodes read them: the bumped channel's
entry goes back to the version the node really read, or disappears when it never read one.

## Restoring channels from a checkpoint

Channels are restored from a checkpoint. Every channel whose stored form is present in the checkpoint
is restored from it, and a channel with no stored form is restored from the absent form. A delta channel
or a binary-operator aggregate that has a channel version but no stored form is rebuilt from its delta
history: a delta channel by restoring the nearest seed and replaying the writes oldest first through
`replay_writes`, a binary-operator aggregate by applying the writes one at a time so a second overwrite
is not rejected. All the channels that need a history are fetched in one call to the saver. When a
channel needs a history and no saver or no configuration was passed, the restore fails before any
channel is built, with an error that names the channels.

## Declaring the channels of a typed state

The channels of a typed state are declared explicitly, because a Haskell record has no runtime annotation
to read. A declaration binds three types: the state record that a node reads, the record of channel
values that holds the live channels, and the record of updates that a node writes, with one field per
channel. Each field names its channel kind, gives the channel's initial value, reads and writes the
channel in the channel record, and places the channel's value in the state record; a field with an empty
channel places the declared initial value in the state record while the channel stays unavailable. The
declaration applies one step's updates by extracting each declared field's optional update, calling that
channel's update once with the whole list, and reporting whether any channel changed; it assembles the
state record from the channels; it delegates availability, consume, finish and copy to each channel; and
it turns the channel record into a checkpoint map and back. Nothing in the declaration is read from a
runtime annotation or a type name, so a field that the declaration does not name cannot be updated or
checkpointed.

---

[Documentation map](../README.md#documentation)
