# Live subagent cancellation ownership

The internal live adapter is `H.Session.CodeMode.LiveSubagents.call(fence, args)`.
It returns ordinary tool output (`{:ok, output}`) or a bounded typed failure
(`{:error, code, message}`). The live catalogue fixes `mode` to `wait`, `start`,
or `await`; the direct `subagent` tool is unchanged.

## Stored boundary

A live `wait` submits a fresh request and owns that exact submission. The outer
unsafe `code` task stores at most 32 records under
`memos["code_subagent_ownership"]`. Each record contains only `session_id`,
`conversation_id`, `request_id`, and `cleanup` (`pending` or `done`). No inner
task, prompt, result, callback, interpreter state, or workflow is stored there.
Normal child sessions/submissions retain their normal independent history.
`start` transfers no cancellation obligation to the outer invocation; `await`
requires an explicit request ID and only observes.

For a new child, the callback first creates an **empty**, lineage-anchored session,
then commits ownership on the outer task, then submits work. A crash between
empty creation and ownership can leave an empty child; it cannot leave an
admitted request. This is intentionally not a promise that ownership precedes
session creation. Recovery never recreates a missing session or resubmits work.

The target single writer conditionally cancels the exact request. Missing
requests become terminal submission tombstones, so cancellation before admission
fences a delayed submit through normal request-ID deduplication. Queued requests
are withdrawn individually. Active cancellation requires an exact single-request
generation/automatic-compaction match. Terminal requests are no-ops, even when a
later request is active. Ambiguous ownership fails closed, never broad-aborts.

Invocation-owned submissions enter isolated runs. Inbox promotion does not merge
them with other follow-ups; tool rounds and automatic compaction leave unrelated
steering queued. Cancellation leaves unrelated inbox work queued, consistent with
existing abort semantics; an explicit continue promotes its oldest segment. When
that segment is an isolated request, continue gets an immediate completed receipt
and is not merged into the promoted run. Remaining segments stay queued. An
already-queued manual compaction is promoted after targeted cancellation, just as
at the normal targeted-abort boundary.

## Lifecycle and limitations

A coordinator timer notices ended/dead/expired outer invocations and revoked
code/subagent grants. Cancellation runs in at most four supervised ephemeral
effect workers per session, outside the parent single writer and storage commit.
Each target acknowledgment is persisted independently; one suspended target does
not hold up the others. Failed obligations use runtime-only exponential backoff
from one second to sixty seconds. Live scopes and in-flight cleanup workers are
checked once per second; all-failed closed scopes sleep until their next retry.
At most 128 pending obligations per session may be admitted (in addition to the
32-record per-invocation limit). Only successful target acknowledgments change
cleanup to `done`. An ambiguous ownership commit failure stops all further cleanup
writes immediately; recovery reconciles durable records rather than continuing
against uncertain store state. Pending obligations survive terminal outer status, keep catalog `active`
true, block idle unload, and are retried after coordinator/VM restart. Missing,
quarantined, or temporarily unavailable targets remain pending rather than being
silently forgotten or recreated. Shutdown/crash can interrupt cleanup; recovery
retries cancellation only. No exactly-once effect or JavaScript replay is claimed.

The parent's successful `:own` acknowledgment is the dispatch handoff point:
current grants, deadline, budget, identity and capacity have been checked, and a
wait's ownership has committed. Target admission is a subsequent child commit,
not a globally atomic cross-session grant check. `start` hands off background
work at that point. A wait handed off before parent death/revocation can still
race target admission against cancellation; the target tombstone orders those
operations atomically at the child, not at the parent. Cancellation is eventual.
A child may make progress during recovery before its parent's cancellation arrives. Already completed effects cannot be undone.
The child must remain available for cleanup to finish. A target that cannot be
resolved can therefore keep its parent's cleanup obligation active indefinitely.

Admission rechecks current Code Mode grants, deadline, contract, approval policy,
and parent cost/elapsed budget before dispatch. Ordinary child depth, target
lineage, workspace, model/thinking, and read-only restrictions are reused. New
live children inherit configured per-run budget limits. This is **not** an
aggregate parent-plus-children cost reservation or hard monetary cap.

## Evidence

- `test/h/code_mode/subagent_target_test.exs`: tombstone/admission race, exact
  queued/active cancellation, later-run safety, isolated promotion, steering,
  continue progress, automatic-compaction cancellation, queued manual-compaction
  promotion, and target-coordinator recovery.
- `test/h/code_mode/live_subagents_test.exs`: parent crash cleanup, terminal
  ownership recovery, background/observer survival, bounded identities,
  inherited child budget, call-256 reauthorization, and responsiveness while a
  target is suspended, bounded concurrent cleanup, runtime backoff, session admission
  limits, revocation, and stopping on ambiguous cleanup writes.
- `test/h/code_mode/subagent_ownership_vm_test.exs`: SIGKILL and a fresh BEAM with
  file storage; terminal ownership recovers by cancellation only, with no child
  creation/submission/provider call, and fences subsequent late admission.

The VM fixture seeds the terminal ownership crash boundary directly. It does not
exercise a native WASM runner across a VM crash; JavaScript is never resumed.
