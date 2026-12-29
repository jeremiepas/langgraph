# Task execution, managed values and validation

The task-execution layer runs the tasks of one step of the graph, keeps the per-task counters, offers
the values that depend on the step, and refuses a malformed graph before a run. It follows
`langgraph/pregel/_runner.py`, `_executor.py`, `_validate.py`, `langgraph/_internal/_future.py`,
`_scratchpad.py` and `langgraph/managed/`. It lives in seven modules, imported on their own:

- `LangGraph.Pregel.Runner`: the executable task, the tick options and the runner.
- `LangGraph.Pregel.Executor`: the scoped background executor.
- `LangGraph.Concurrency`: the handle of a running action, waiting, cancelling and chaining.
- `LangGraph.Scratchpad`: the per-task counters and resume values.
- `LangGraph.Managed.Base`: the managed value specification and its registry.
- `LangGraph.Managed.IsLastStep`: `IsLastStep` and `RemainingSteps`.
- `LangGraph.Pregel.Validate`: the checks of a graph before a run.

The concurrency is structured concurrency over `async`; no second future type is exposed, and the
Python `asyncio`, `concurrent.futures` and `contextvars` machinery is not ported.

## Running the tasks of a step

The runner starts every task of a step at the same time and hands control back to the caller as each
task finishes, so the order in which the tasks finish does not have to be the order in which they
started. A step ends only after every task has finished or has been cancelled. Two nodes that sleep
for 1 and 2 seconds in the same step take less than 3 seconds, not the 3 their sleeps add up to.

Each task runs under its own retry policy, independently of its siblings, through the `runWithRetry`
of `LangGraph.Retry`. Before a retry the attempt discards the writes of the failed attempt and resets
the interrupt counter, and only the writes of the successful attempt are committed. A node that
retries twice does not make its sibling run again.

The runner accepts a timeout for the whole step. When it expires the runner cancels the tasks still
running, waits for them and raises a timeout failure, an `IOException` of type `TimeExpired` with the
message `Timed out` (the Python `TimeoutError`); the writes of the tasks that finished before the
deadline are kept. When tasks of the step interrupted before the deadline, their interrupt is raised
instead, as in Python.

`tick` is exception-safe: if the thread running it is cancelled, an outer timeout fires, or the write
function or the yield callback throws, every task the tick started is cancelled and awaited before the
exception propagates, so cancelling a run does not wait for the nodes of the step to return.

## Committing writes

A task's writes go to the checkpoint write function when that task finishes, whether it succeeded or
failed. A task that produced only control writes records a no-writes marker, a cancelled or failed task
records an error write after the writes it already had, and each record is kept under the task's own
identifier. A task cancelled because a sibling failed or the step timed out is recorded too. A task that succeeded
before a sibling failed keeps its writes: after two nodes where one writes `2` and the other raises, the
pending writes of the checkpoint hold the write `("value", 2)` and the error write, each under its own
task.

## Failures and interrupts

The first failure stops the other tasks. A failure that is neither an interrupt nor another bubble-up
signal makes the runner cancel the tasks still running, wait for their cancellation and re-raise that
first failure. A failure that a node error handler has taken over does not stop the other tasks: the
runner records the failed node on `__error_source_node__`, starts the handler task built by
`runnerScheduleErrorHandler` in the same step, and does not re-raise the failure. A failure of the
handler node itself is not taken over.

An interrupt is not a failure. It never cancels the siblings of its task. When several tasks of a step
interrupt, the runner waits for the others to finish, collects all the interrupts into one interrupt and
persists each interrupt value together with the resume writes of its task. Two parallel tasks that
interrupt with `"a"` and `"b"` pause the step with both interrupts; the caller answers them one after
the other, and a node after the step runs only when both answers have been applied.

## The background executor

`withBackgroundExecutor` opens a scope in which actions are submitted with `SubmitFlags`. When the scope
exits it cancels every task flagged for cancellation on exit, waits for every submitted task and
re-raises the first failure of a task flagged for re-raising. A cancelled task is not a failure, and a
task that raises an interrupt or another bubble-up signal is never re-raised on exit. When the body of
the scope already fails, the executor still cancels and waits, but the body's failure wins and no second
failure is raised. When the scope is ended by an asynchronous exception, or one arrives while it waits on
exit, every submitted task is cancelled, flagged or not. An optional concurrency limit bounds how many
actions run at once.

## Handles and chaining

An `AsyncHandle` stands for a running action and can be waited on or cancelled. `chainAsync` links a
source to a destination: the destination receives the source's result or its failure, and cancelling a
destination that is still pending cancels the source. `waitAny` returns the first handle to finish, and a
wait reports a cancellation as its own case rather than as an ordinary failure.

## The scratchpad

Each task has a `PregelScratchpad` with the current step, the stop step, a call counter, an interrupt
counter, a subgraph counter, the resume values and a null-resume reader. The call counter and the
interrupt counter start at `0` and grow by `1` per call and per interrupt, so a task that makes three
calls and two interrupts reads `0`, `1`, `2` and `0`, `1`. The null-resume reader returns the next
unconsumed resume value, or the default it is given when none is left. (Matching a resume value to an
interrupt identifier before the positional value is done by `interrupt` in `LangGraph.Interrupt`, not by
the scratchpad.) `newTaskScratchpad` gives a child task its own
counters and an empty resume list, while its null-resume read goes through the parent, so a nested task
can consume a single-value resume.

A node that calls `interrupt("First interrupt")` and then `interrupt("Second interrupt")` resumes in call
order: the caller answers with `Command(resume="step1")` and then `Command(resume="step2")`, the first
two runs pause on the first and the second interrupt, and the third returns
`{"steps": ["step1", "step2"]}`.

## Managed values

A managed value is a specification with a `get` function from the scratchpad to a value. A state field
declared with such a specification is registered in the managed mapping, not as a channel, and a node
may read it although it is no channel. (The declaration of a state field, plain, optional or required,
belongs to the state graph builder.) The library provides two:

- `IsLastStep` is true exactly when the current step equals the stop step minus one.
- `RemainingSteps` is the stop step minus the current step.

With stop `5`, `IsLastStep` is true at step `4` and false at step `3`, and `RemainingSteps` is `3` at
step `2` and `1` at step `4`.

## Validating a graph

`validateGraph` checks a graph before a run and reports a `ValidationError`. It refuses a channel, a
managed value or a node whose name is reserved, with the messages `Channel name '<name>' is reserved`,
`Managed name '<name>' is reserved` and `Node name '<name>' is reserved`; the reserved names are the
Python `RESERVED` set plus `__start__`. It refuses a node that reads a channel that does not exist, with
`Node <name> reads channel '<chan>' not in known channels: '<sorted>'`, and a trigger that names a
channel that does not exist, with `Subscribed channel '<chan>' not in known channels: '<sorted>'`; the
known channels are sorted and truncated to 100 characters. The checks run in the Python order: reserved
channel and managed names, then node by node its name and its reads, then the triggers, the input, the
output and stream channels and the interrupt nodes. It refuses an input channel that no node subscribes to (`Input channel
<name> is not subscribed to by any node`) and an output or stream channel that does not exist. A node
name in `interrupt_before` or `interrupt_after` must be a node, unless it is the wildcard `*`; an unknown
one is refused with `Node <name> not in nodes`.

`validateKeys` checks a set of keys against the channels: a key that does not name a channel is refused
with `Key <key> not in channels`, and an absent key list is accepted.

---

[Documentation map](../README.md#documentation)
