# Live Code Mode waits and subagents — implementation plan

**Status: proposal, not implemented.** Live JavaScript currently supports ordinary
worker tools; signal/subagent tools remain directly available outside JavaScript.
This document separates the next slice from the implemented cancellation boundary
in [Code Mode](code-mode.md). Ownership defaults require agreement before rollout.

## Invariants

- One durable unsafe outer Code Mode invocation. No durable inner tool tasks,
  interpreter checkpoints, source replay, or implicit reconstruction of calls.
- Child sessions and submissions remain normal durable daemon effects. Signal
  queue consumption remains durable domain state, not a persisted JavaScript wait.
- Lineage, cancellation ownership, observation, supervision and navigation are
  distinct. A child session's parent anchor never grants blanket cancellation.
- All calls retain current authorization, schema, approval, cwd and budget checks.
  Waiting holds no writer lease. There is no live JS process/network API.

## Proposed API and ownership

Use the existing subagent argument semantics through a documented live adapter,
not the old restricted read-only `agents.wait` plan adapter. Exact namespace names
are finalized with the contracts; the direct `subagent` tool remains unchanged.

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

In-memory cleanup alone cannot promise cancellation after a VM restart. Two
honest choices need discussion:

1. Persist bounded ownership identities/policy on the outer task or child
   submission. Recovery may **cancel existing work only**, never create/resubmit
   or resume source. This is cancellation bookkeeping, not a durable call log.
2. Keep ownership entirely ephemeral. Runtime cancellation works, but after a VM
   crash admitted child work can remain running/recover independently. Document
   that limitation rather than implying crash-safe scope cancellation.

The recommendation is (1), with a narrow concrete representation selected during
implementation. Store IDs and policy only; never callback/PID/arguments/promises.
The prior discussion's no-inner-persistence requirement must not be silently
expanded to include such ownership records without agreement.

## Implementation milestones

### 1. Bounded concurrent bridge ownership

Replace the single delegate with a bounded invocation-local table of call IDs,
workers and monitors. Process replies independently so a signal wait cannot block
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
waiter, deterministic order across direct and live waiters. Commit consumption
before resolving a promise. Timeout/cancellation versus delivery is ordered by
the coordinator; a consumed signal is not requeued after a script crashes.

**Durable consumption does not guarantee observation by JavaScript.** A crash
between commit and delivery loses the observation, not the consumption. No
persisted live waiter is reopened. Test prequeued signals, registration races,
duplicate delivery, timeout, cancellation, competing consumers and VM restart.
Review existing queue/history bounds separately from runtime waiter capacity.

### 3. Submission-scoped subagent adapter

Reuse concrete admission, depth/grant restrictions, workspace choice and child
budget enforcement. Allocate unique request identities for each actual submit.
Expose precise child session/conversation/request IDs in results and normal child
navigation, including background submissions whose return value was lost.
Watch registration followed by outcome query prevents missed settlement events.

Add a target-side conditional cancellation operation before claiming scoped
cancellation. A query followed by conversation-wide abort is unsafe: a later,
unrelated request may have become active. Queued work should be withdrawn;
terminal work is a no-op; active work requires an exact owning-request/run match.
For submissions merged into one run, define shared cancellation explicitly or
prevent invocation-owned submissions joining unrelated work.

If crash-safe ownership is selected, close cancel-before-submit races using
fenced child admission or a narrow request cancellation tombstone. Recovery must
not treat a transient lookup failure as permission to resubmit. Ownership cleanup
obligations survive outer terminal state until resolved, without reviving JS.

### 4. Contracts, integration and failure validation

Only advertise the adapters once executable. Provide real async examples for
parallel review, background start then explicit await, and signal wait alongside
triggering work. Validate fake-provider child budgets/authority, read-only and
writable children, exact-request cancellation, no ownership transfer on await,
background survival, cleanup on uncaught errors, child failures, daemon restart
and ambiguous admission. No paid calls, transport or workflow framework.

## Open decisions

- Crash-safe cancellation ownership metadata versus intentionally ephemeral
  ownership across VM failure.
- `start` explicitly background by default (recommended to match direct-tool
  semantics), versus a separate explicit detach flag.
- Initial resident-wait timeout and concurrency limits. These must support useful
  subagent durations without silently consuming unbounded runner capacity.
