# Execution graphs and the H.app user experience

**Status: proposed presentation, not an implemented graph API.** Airflow is a useful interaction reference, not a proposed dependency or scheduler replacement. See [V1–V2](sources.md).

## Show the truth about execution

There are at least four distinct structures in H:

1. History ancestry: which entries a conversation sees.
2. Work ownership: what owns/cancels a task or submission.
3. OTP supervision: which runtime processes restart together.
4. Client navigation: what the user is inspecting.

A Code Mode **dependency graph is a fifth projection**, not permission to collapse the others. A join can depend on two tasks without either being its owner. A child session's launch entry is provenance, not a dependency edge or an OTP parent. Clicking a node must not fork history or change ownership.

Use a graph only for observable host operations and explicit job steps. Arbitrary JS can contain loops, dynamic branches, recursion and data-dependent calls. Do not promise to extract a complete static Airflow DAG from arbitrary code. Instead provide:

- **Planned graph:** only for a validated explicit job/plan; unknown map cardinality appears as unresolved.
- **Observed execution graph:** committed operations and dependencies actually admitted so far.
- **Source view:** original code with host-call source locations where available, and a clear statement that pure local computation is not individually traced.

Loops become indexed invocation nodes or a collapsed map group. Retries are attempts of the same logical step, not cycles back through the dependency graph. A new repair/verification pass is a new bounded phase linked to its prior evidence.

## A useful audit view

```text
[Manifest: 84 files at revision …]
                 |
       [Audit map: concurrency 2]
       65 complete · 2 running · 1 blocked · 16 queued
            /                   \
 [test A · audit]          [test B · audit]
         |                       |
 [proposed patch]           [no change]
         |                       |
 [approval → apply]         [evidence]
         |                       |
 [verify · interrupted]          |
            \                   /
          [Reduce coverage + findings]
                     |
          [Integration verification]
```

This is illustrative. The blocked/interrupted item means the report is incomplete. A reducer may produce a partial report under `all_settled`; that is not equivalent to every upstream item succeeding. The UI must show missing/failed/skipped counts and coverage denominator.

Start with a **sortable item table/grid**. Hundreds of per-file nodes are often more useful as rows than a hairball graph. Columns: item/path, phase, state, elapsed time, cost/token usage, evidence, changes and next action. Airflow's dynamic mapping demonstrates why map expansion, limits and lazy result loading matter; its grid and graph separate operational status from dependencies.

## Proposed view model

Do not serialize task internals directly. Build a pure bounded projection with namespaced identities:

```text
run: id, session_id, conversation_id, launch_entry_id,
     catalogue/runtime_revision, source_ref, committed_cursor,
     summary_counts, limits, usage, partial

node: id, task_ref?, logical_step_id, item_id?, label, kind,
      state, blocked_reason?, attempt_count, timing, usage,
      source_location?, input_summary, result_summary, artifact_refs

edge: from, to, kind = depends_on | owns | spawned_at | evidence_from
```

The default graph draws `depends_on`. Ownership and provenance are optional overlays or inspector links, not misleading arrows with identical styling. IDs include session identity because task IDs alone are not globally unique. Runtime PIDs/ports/refs, credentials and raw checkpoints never enter this view.

Edge existence should come from admitted explicit dependencies/handles. Do not infer causality from timestamp ordering, textual labels, or the fact that a result was printed nearby. Unrecorded JS dataflow remains unrecorded; label the graph as partial where appropriate.

### States and language

- `pending` / queued: admitted or planned, not started; distinguish those cases.
- `running`: active effect/evaluator.
- `waiting`: approval, workspace, child settlement or external signal; show the reason.
- `sleeping`: durable timer/backoff; render provider retry as active **Retrying**, not operator failure.
- `terminal`: completed, failed, cancelled, skipped or interrupted outcome.
- `interrupted / outcome uncertain`: visually distinct from ordinary failure; warn that repeating may duplicate an effect.

Keep these as view mappings of H's actual state/outcome, not a competing state machine in LiveView. Color must not be the only indicator. Include text/icons and keyboard-accessible focus.

## Inspector and user actions

Selecting a node opens a bounded inspector:

- Normalized function/arguments with sensitive fields omitted; effective environment/root.
- Policy/replay classification, approval decision and who/what authorized it, where the protocol supports that evidence.
- Input revision, stable item identity and catalogue/runtime version.
- Host-owned output/evidence, truncation status and links to artifacts or child conversation.
- Attempt timeline and why a retry was/was not allowed.
- Committed state versus ephemeral streaming preview.

Actions use existing daemon commands where possible:

- Inspect source, logs, result and child session.
- Approve/deny the exact pending operation.
- Cancel selected task or explicitly cancel the owned job.
- Reconcile an uncertain outcome.
- Create a **new attempt** with a displayed policy/revision check.

Do not copy Airflow's "clear and rerun" semantics wholesale. H may be editing files or launching external work. A retry button must never silently replay an unsafe interrupted effect. Similarly, "mark successful" must not manufacture test evidence. Cancelling a displayed subtree is wrong unless it corresponds to an explicit ownership operation validated by the daemon.

Display `paused for budget`, `waiting for workspace`, `awaiting approval` and `provider retry` distinctly so users know whether action is needed. A sleeping retry does not need an attention badge just because it is not running.

## Existing seams and required additions

Current code:

- [`H.Session.Tree`](../../lib/h/session/tree.ex) and [`HWeb.SessionTree`](../../clients/web/lib/h_web/session_tree.ex) project history ancestry and assume single-parent tree navigation. Do not force dependency joins into their `parent_id` model.
- [`H.Transcript`](../../lib/h/transcript.ex) and [`HWeb.Transcript`](../../clients/web/lib/h_web/transcript.ex) reduce durable/ephemeral updates with bounded presentation state.
- [`HWeb.Backend`](../../clients/web/lib/h_web/backend.ex), [InVM](../../clients/web/lib/h_web/backend/in_vm.ex), [HTTP](../../clients/web/lib/h_web/backend/http.ex) are the transport-parity seam.
- [`H.Task.to_wire/1`](../../lib/h/task.ex) already avoids dumping full checkpoints/memos.

Propose a separate execution-view query/projection, not a modification of history ancestry. The daemon owns authorized snapshots/pages and cursor-based committed updates; both backend transports and terminal consume the same semantics. Streaming node output may be ephemeral; only commits advance the durable cursor. Reconnect requests a snapshot if the event window was lost. Unloaded sessions can answer from persisted summaries/pages without recreating a sandbox just to draw the graph.

Keep selection, pan/zoom, fold state, filters and layout in client state/URL. Start with server-side summaries and lazy expansion of map groups. Fetch node details only when selected. Bound nodes/edges/results per page and preserve a visible "more items" count. Avoid retaining every log byte or every child conversation in a LiveView assign.

No graph library is required for the first table and simple layered SVG. If joins and large layouts later need a library, evaluate it separately against bundle size, licensing, accessibility and pagination; do not make a UI library part of core execution storage.

## Acceptance checks

- A 1,000-item synthetic map remains navigable with collapsed groups and paged details; set actual performance targets during the UI spike.
- Reload, reconnect and out-of-order ephemeral updates cannot resurrect an old attempt.
- Web InVM and HTTP clients show the same state and authorized actions; terminal has an equivalent compact status/table view.
- Late joins and dynamically added items do not change stable node identity.
- Dependency joins do not alter ownership, cancellation or history.
- A cancelled/uncertain effect never appears green because a parent summary says "done".
- Source/log strings are rendered as text; no generated HTML, Mermaid script or executable code is trusted as layout input.
- Raw private/internal fields and credentials are absent from snapshots, SSE and artifacts.
- Simultaneous clients can inspect different nodes without mutating shared navigation state.
