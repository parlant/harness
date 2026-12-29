# Live Code Mode waits and subagents — accepted design

**Status: implemented.** The user selected
**minimal durable cancellation ownership**. This document records the agreed
boundary; [Code Mode](code-mode.md) describes the validated execution surface.
No durable inner-call workflow or replay is introduced.

## Invariants

- One durable unsafe outer Code Mode invocation. No durable inner tool tasks,
  interpreter checkpoints, source replay, or implicit reconstruction of calls.
- Child sessions and submissions remain normal durable daemon effects. Signal
  queue consumption remains durable domain state, not a persisted JavaScript wait.
- Lineage, cancellation ownership, observation, supervision and navigation are
  distinct. A child session's parent anchor never grants blanket cancellation.
- All calls retain current authorization, schema, approval, cwd and budget checks.
  Waiting holds no writer lease. There is no live JS process/network API.

## API and ownership

Use the existing subagent argument semantics through a documented live adapter,
not the old restricted read-only plan adapter. The live IDs are `agents.wait`,
`agents.start`, `agents.await`, and `signals.wait`. Direct controls remain available.
Exact-request cancellation is internal cleanup, not an additional JavaScript API.

| Operation | Effect / owner | Outer invocation ends |
| --- | --- | --- |
| Signal wait | Ephemeral competing consumer owned by invocation | Remove subscription and timer |
| Subagent `wait`, with prompt | Submit new work, then await that exact request; invocation owns the submission | Request cancellation of unfinished owned work |
| Subagent `start` | Explicit background submission; return exact IDs | Admitted work continues |
| Subagent `await`, explicit request ID | Observe an existing submission; no ownership transfer | Remove watch only |
| Explicit targeted cancel | Cancel exact queued request/active run | Does not delete child session/history |
| Explicit broad `abort` | Existing conversation-wide control, clearly documented | Never inferred from merely awaiting a child |

Ownership concerns the **submission**, not the whole session. A new child records
its immutable launch lineage using the outer tool's assistant entry/task anchor.
Later independent submissions to that session must not be killed by cleanup of
an earlier invocation. `start` is the explicit handoff for work intended to outlive
JavaScript. A caught tool error does not cancel unrelated work; uncaught failure,
outer cancellation/deadline and invocation termination close its owned scope.

## Accepted minimal durable ownership

Persist bounded ownership identities/policy on the outer task. Recovery may
**cancel existing work only**, never create/resubmit or resume source. This is
cancellation bookkeeping, not a durable call log. Store submission identities and
cleanup state only; never callback/PID/arguments/promises. Ownership concerns the
exact child request, not the entire session. Retain pending cleanup obligations
until resolved even after the outer invocation becomes terminal.

The rejected alternative was entirely ephemeral ownership, which would let
admitted children survive the parent after VM failure without a cleanup record.

## Implemented boundaries

### 1. Bounded concurrent bridge ownership

A bounded invocation-local table holds call IDs, workers and monitors. Replies
are processed independently so a signal wait cannot block
a call that starts the operation producing the signal. Preserve total-call,
frame, guest CPU and aggregate output bounds; configure active-call/child limits.
A terminal invocation closes admission and cancels outstanding owned work.
Separate guest computation budget, per-wait timeout and invocation wall deadline;
long waits must not implicitly remove the native watchdog or allow unlimited
resident interpreters. Tests cover Promise.all, rejection, out-of-order results,
late messages, cancellation and lease cleanup. Parallel mutations must not share
a reentrant lease-holder identity accidentally.

### 2. Ephemeral signal wait adapter

Coordinator atomically checks the existing queue and registers an ephemeral waiter
when empty. Preserve session-wide competing-consumer semantics: one signal, one
waiter, shared coordinator registration order across direct and live waiters
(not outer task age). Recovered direct waits precede new registrations, with
stable task-ID ordering among recovered waits. Registration order is runtime-only.
Commit consumption
before resolving a promise. Timeout/cancellation versus delivery is ordered by
the coordinator; a consumed signal is not requeued after a script crashes.

Signal timeout rejects with `code: "signal_timeout"`; it does not resolve a
successful `timed_out` result. This matches the existing direct `wait_signal`
result, which has `is_error: true`, diagnostic `signal_timeout`, and details
containing `timed_out: true`. Reaching the outer invocation deadline instead
rejects with `invocation_expired`.

**Durable consumption does not guarantee observation by JavaScript.** A crash
between commit and delivery loses the observation, not the consumption. No
persisted live waiter is reopened. Test prequeued signals, registration races,
duplicate delivery, timeout, cancellation, competing consumers and VM restart.
Queued signal dedup identities are pinned until consumption. Consumed history
retains 512 records; new pending deliveries cap at 1024 per session, independent
of runtime waiter capacity.

### 3. Submission-scoped subagent adapter

Reuse concrete admission, depth/grant restrictions, workspace choice and child
budget enforcement. Allocate unique request identities for each actual submit.
Expose precise child session/conversation/request IDs in results and normal child
navigation, including background submissions whose return value was lost.
Watch registration followed by outcome query prevents missed settlement events.

Target-side conditional cancellation matches exact submissions. A query followed by conversation-wide abort is unsafe: a later,
unrelated request may have become active. Queued work should be withdrawn;
terminal work is a no-op; active work requires an exact owning-request/run match.
For submissions merged into one run, define shared cancellation explicitly or
prevent invocation-owned submissions joining unrelated work.

Close cancel-before-submit races using
fenced child admission or a narrow request cancellation tombstone. Recovery must
not treat a transient lookup failure as permission to resubmit. Ownership cleanup
obligations survive outer terminal state until resolved, without reviving JS.

### 4. Contracts, integration and failure validation

The executable adapters include real async examples for
parallel review, background start then explicit await, and signal wait alongside
triggering work. Tests exercise fake-provider child budgets/authority, read-only and
writable children, exact-request cancellation, no ownership transfer on await,
background survival, cleanup on uncaught errors, child failures, daemon restart
and ambiguous admission. No paid calls, transport or workflow framework.

## Accepted limits

`start` is explicitly background by default, matching direct-tool semantics.
Live waits retain a runner admission slot and the existing 120-second invocation
wall deadline; they are not zero-worker parked waits. Keep the 121-second native
watchdog and 125-second coordinator deadline. Direct tools remain the option for
longer durable parking. The bridge permits at most 32 concurrent calls and 256
total calls. Guest fuel and job budgets remain separate and are never reset by
waiting or receiving replies.

## Concrete implementation and caveats

See [minimal ownership records and recovery](code-mode-subagent-ownership.md) for
precise persistence and admission semantics. New children are created empty before
ownership commits; submission occurs afterward. A crash in that gap can leave an
empty child, not submitted work. Parent authorization and child admission are not
a globally atomic operation. `start` hands off at the parent's authorization
acknowledgment; exact target cancellation/tombstones order races at the child.
There is no aggregate parent-plus-children monetary reservation.

The outer task retains at most 32 ownership records. A session admits at most 128
pending cancellation obligations. Cleanup has four concurrent workers with
independent acknowledgments and 1–60 second runtime retry backoff; obligations
are durable, cleanup workers and timers are not. Unavailable/ambiguous targets
remain pending and may prevent idle unload. Cancellation never undoes effects.
