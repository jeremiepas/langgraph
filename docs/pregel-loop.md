# The superstep loop and the state operations

The loop plans the tasks of each step, runs them, applies their writes to the channels, saves a
checkpoint and repeats until no task remains. Around it, a compiled graph runs, streams, reports its
state, lists its history and takes updates. The layer follows `langgraph/pregel/_algo.py`, `_loop.py`,
`_io.py`, `_task_status.py`, `debug.py`, `main.py` and `langgraph/_internal/_replay.py`. It lives in
nine modules, imported on their own:

- `LangGraph.Pregel.Constants`: the reserved names, the push and pull markers, the namespace
  separators and the null task identifier.
- `LangGraph.Pregel.IO`: the mapping of an input to writes and of the writes of a step to chunks.
- `LangGraph.Pregel.Algo`: the task planner, the task identifiers and the application of writes.
- `LangGraph.Pregel.TaskStatus`: the status of the tasks of a checkpoint, read from its pending writes.
- `LangGraph.Pregel.Debug`: the `task`, `task_result` and `checkpoint` events.
- `LangGraph.Pregel.Replay`: the replay and fork state.
- `LangGraph.Pregel.Start`: how a run starts (empty, fresh, resume or replay).
- `LangGraph.Pregel.Loop`: the loop handle, its start, its tick and its durability modes.
- `LangGraph.Pregel.Graph`: the compiled graph and its public operations.

## Names and constants

`START` is `__start__`, `END` is `__end__`, the hidden tag is `langsmith:hidden` and the null task
identifier is `00000000-0000-0000-0000-000000000000`. A write to a reserved name or to the task channel
`__pregel_tasks` is never applied as a channel write.

## Tasks of a step

A step holds two kinds of task. Each pending `Send` of the task channel becomes a push task. Each node
with a subscribed channel whose version is greater than the version the node last saw in `versions_seen`
becomes a pull task. A node whose trigger channels are all available but whose versions did not change
is not scheduled, and a graph in which no channel has a version yet holds no pull task. The plan may
be narrowed by the channels updated in the previous step and the channel-to-nodes trigger map; the
narrowed plan gives the same tasks as the full scan. Two nodes in a chain, `one` reading `input` and
writing `inbox` and `two` reading `inbox` and writing `output`, run one per step, so the input `2`
gives `3` and then `4`.

A task identifier is a UUID-shaped text computed from the checkpoint identifier, the task's checkpoint
namespace, the step, the node name and the trigger names or the index of the `Send`. The same graph
position planned twice against the same checkpoint gets the same identifier, so the pending writes of a
failed run go back to the same task on the resume; a different step or node gets a different one. The
namespace of a task is the parent namespace, the node name and the identifier.

## Applying the writes

All the writes of a step are applied in one transition. The engine records the version of every channel
a task read in that task's `versions_seen`, consumes the non-reserved channels the tasks triggered on,
groups the writes per channel and updates each channel once with all its writes, gives every available
channel that was not written the empty update, and, when no updated channel triggers a node any more,
finishes every channel. A write to a channel the graph does not declare is ignored with a warning. An
update that changes a channel moves it to the next version the saver returns. A channel counts as updated
only when its update changed it and it is available afterwards, so a channel that stays unavailable, or
that the update left unchanged, does not count, and the channels are finished as soon as no changed
channel triggers a node. Two tasks that write `2` and `3` to an additive channel holding
`1` leave it at `6` in one version transition.

## Input and output

With one input channel the whole input is written to it. With several, the input is a map; a key that
names no input channel is skipped with a warning, and an input that is not a map is refused. A `Command`
input becomes a task-channel write or a `branch:to:<node>` write for its `goto`, a resume write, and the
writes of its `update`, all under the null task identifier; a `Command` addressed to the parent graph is
refused at the root. The loop stores all of them as pending writes of the null task and applies the
null-task writes before the first step, so the `update` of a resume reaches the state and a `goto` starts
its node. A `Send` becomes a push task of the next step; the pending `Send` packets are saved with the
checkpoint, under the task channel name, so a paused run keeps them.

A `values` chunk is produced only when an output channel changed, and holds the output channels. An
`updates` chunk groups the writes of each task under the task name: a `return` write is the value, a task
with only control writes reads `null`, and repeated writes to one channel are a list of
`{"channel": value}` entries. A hidden task, a task whose first write is an error and a task whose first
write is an interrupt are left out, and a task served from the cache adds
`{"__metadata__": {"cached": true}}`. Streaming the chain above with `updates` yields
`{"one": {"inbox": 3}}` and then `{"two": {"output": 4}}`.

## Starting, ticking and stopping

The loop loads the latest checkpoint of the thread, or the one a checkpoint identifier addresses, or
starts from an empty one. It is a resume when a checkpoint exists and the input is absent, is a
`Command` or repeats the previous run identifier; otherwise the input is applied and an input checkpoint
is saved. A resume marks every current channel version as seen by `__interrupt__`, so a paused node is
not triggered again by a version it already read. A second invocation on the same thread continues its
state: with an additive `total`, the inputs `2` and `3` give `2` and `5`, and `total` ends at `7`, while a
new thread given `5` ends at `5`.

One tick plans the tasks, stops at a before-breakpoint, emits the task events, runs the tasks without
writes, applies the writes, clears the pending writes, saves a checkpoint with source `loop` and checks
the after-breakpoints. The run stops when a step holds no task. The stop step is the first step plus the
recursion limit plus one, and the recursion error is raised after the last saved checkpoint has been
streamed; a limit below `1` is refused before the run starts. A chain of 100 nodes needs the limit `100`
and returns `102` for the input `2`.

The durability mode decides when the checkpoint is saved. `sync` waits for the save before the next step,
`async` lets it run beside the next step, and `exit` saves only when the run exits and keeps the writes in
memory until then; when the run exits, whether it ended, paused or failed, it saves that checkpoint and the
pending writes kept in memory against it. A three-node chain compiled with `interrupt_after="*"` keeps 3
checkpoints after one invocation with `sync` or `async` and 1 with `exit`, then 4 and 2, then 5 and 3; the
node that starts the chain carries the hidden tag, so `*` skips it.

The tasks of a step run together through the runner, each under the retry policies of its node, and a
node with a cache policy is served from the cache of the run options when it holds the entry. A task is
committed as it finishes, so a failing task does not keep its siblings from being recorded.

## Failures and resumes

When a task fails, the writes of the tasks that finished stay in the pending writes of the checkpoint
beside the error write of the failed task, and no new loop checkpoint is saved. On the next invocation of
the thread the engine hands the writes back to the finished tasks, reruns only the unfinished ones and
applies the old and the new writes. After two tasks where one writes `{"value": 2}` and the other raises,
the first is called once and the resumed run returns `value = 6`.

## Interrupts

A breakpoint list names the nodes to pause before or after, and `*` means every task without the hidden
tag. A before-breakpoint pauses after the step is planned and before any task runs; an after-breakpoint
pauses after the checkpoint of the step is saved. A breakpoint fires only when a channel version advanced
since the last `__interrupt__` version seen. A paused run is resumed with `Command(resume=...)`.

A node that calls the interrupt action records the interrupt on its task, persists it as an `__interrupt__`
write and in the resume slot of its scratchpad, and pauses the run. A resume value is read from the
`__resume__` writes of the task, first by slot and then by interrupt identifier, so a node that interrupts
in a loop gets one answer per call and pauses again at the next question. When several interrupts wait
for an answer, a resume without an interrupt identifier is refused with an error that asks for it, and a
resume given as a map from identifier to value answers the interrupts it names; the tasks of a step that
interrupt together give all their interrupts in one graph interrupt. A resume value that is a JSON
object is an answer unless all its keys are identifiers of waiting interrupts. A resume value is never
`null`.

## Invoke and stream

`invoke` runs a graph to the end and returns the values of the output channels for the mode `values`, or
the list of chunks for any other mode, with the interrupts when the run paused. `stream` returns the
chunks of one or several modes in the order the events happen, once the run has ended; `streamTo` hands
each chunk to a sink as the run advances. Invoking the chain with `2` returns `4`.

## State, history and updates

`getState` reports the state of a thread. Without a checkpoint identifier the snapshot is live: its values
include the output of the tasks that finished, `next` names only the tasks left to run and `interrupts`
lists only the questions still waiting. With a checkpoint identifier the snapshot describes the step as it
was: the values at its start, every task of the step and every interrupt it raised. A task's result is its
`return` write or its writes to the output channels, a repeated write to one channel is
`{"$writes": [...]}`, a task without an output write reads as unfinished, and its recorded error is the
task error. In the failed-step graph the live snapshot has `values = {"value": 3}` and `next = ("two",)`,
and the snapshot at its checkpoint has `values = {"value": 1}` and `next = ("one", "two")`.

`getStateHistory` lists the checkpoints of a thread newest first, each as a snapshot with its own
configuration, parent configuration and metadata. It accepts a metadata filter, a `before` configuration
and a limit, and reads every tuple before it returns.

`updateState` writes values as if a node had written them. `as_node` names the node; when it is omitted
the engine infers the last node that advanced the state and refuses the update as ambiguous when two did.
`bulkUpdateState` requires `as_node` on every update of a superstep, and an unknown node is refused. The
update runs the writers of the node, applies their writes and saves an `update` checkpoint whose parent is
the checkpoint the caller addressed, so invoking the returned configuration continues from the new branch.

## Subgraphs, replay and forks

A task whose node is a compiled graph runs it as a nested loop. Its checkpoint namespace is the parent
namespace, the node name and the task identifier joined by `|` and `:`, and each call of the same subgraph
task gets a distinct level. The task state of a snapshot carries the subgraph configuration or, with
`subgraphs=True`, the subgraph's own snapshot, and a streamed chunk carries the namespace of its graph:
empty for the parent and the node path for a child.

A run addressed at a checkpoint identifier re-executes the tasks after that checkpoint and leaves the tasks
whose writes are already saved on it. It drops the cached resume writes of that checkpoint, so an
interrupt fires again, and saves a `fork` checkpoint before the replay writes anything, so the original
branch keeps its checkpoints. A subgraph loads the checkpoint it had before the replayed point on the first
visit of its namespace and its latest checkpoint on the next ones. Two updates made from the same
checkpoint start two branches that do not mix.

## Debug events

A run streamed in `debug` mode produces three events. A `task` event carries the identifier, the node name,
the input, the trigger names and the user metadata of the task with the framework keys removed; a hidden
task produces none. A `task_result` event carries the identifier, the name, the error, the result writes of
the output channels and the interrupts. A `checkpoint` event carries the values, `next`, the configuration,
the parent configuration, the metadata and the tasks with their writes, and it matches the history entry
at the same position.

---

[Documentation map](../README.md#documentation)
