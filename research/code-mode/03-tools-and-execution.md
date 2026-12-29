# Tools, capabilities and execution inside H

**Status: design proposal, not implemented.** Local implementation inspected at `d3e3038f47952d7b0ea454d3e1ba75edd15be428` on 2026-12-29. Links below are checkout-relative; [sources](sources.md) records the baseline. This is intentionally a small integration plan, not a workflow/plugin framework.

## Existing behavior to preserve

| Concern | Current source | Consequence for Code Mode |
|---|---|---|
| Tool contracts | [`H.Tool`](../../lib/h/tool.ex), [`H.Harness.Coding`](../../lib/h/harness/coding.ex) | Schema, replay policy, mutation flag and `execute/2`; selection currently means offered direct tools. |
| Admission/execution | [`H.Session.Server.Tools`](../../lib/h/session/server/tools.ex), `prepare_worker/4`, `start_worker/6` | Validate/approve/bind cwd/acquire lease, commit intent, then run worker. Do not bypass this path. |
| Tasks/settlement | [`H.Task`](../../lib/h/task.ex), `Tools.stage_after_tool_settled/7`, [`Generation`](../../lib/h/session/server/generation.ex) | Task ownership can reference another task, but scheduling/settlement assumes generation-owned tool children. Arbitrary nesting is not already supported. |
| Recovery | [`Recovery`](../../lib/h/session/server/recovery.ex), `Tools.recover_unclean_tool_call/3` | Saved and current replay policy must permit replay; unsafe interrupted effects produce an interrupted result. |
| Lease/waits | [`WorkspaceWait`](../../lib/h/session/server/workspace_wait.ex), [`WorkspaceLease`](../../lib/h/workspace_lease.ex), [`State`](../../lib/h/session/server/state.ex) | Exact canonical cwd key; runtime held-lease/wait slots are per conversation. Not a nested reference-counted lock stack. |
| Signals | [`H.Session.Signals`](../../lib/h/session/signals.ex) | Durable queue/deadlines; one matching waiter wakes, not a general broadcast barrier. |
| Delegation | [`H.Session.Subagents`](../../lib/h/session/subagents.ex) | Step-anchored fresh child sessions, direct-child controls and parked wait/await. Modes have different interruption behavior. |
| Projection | [`H.Context`](../../lib/h/context.ex) | Provider messages pair assistant call IDs with results; orphan nested tool results are not a supported trace format. |
| Client state | [`H.Transcript`](../../lib/h/transcript.ex), [`H.Task.to_wire/1`](../../lib/h/task.ex) | Explicit bounded views, not raw checkpoint/memo dumping. |

See the [current architecture](../../docs/architecture.md) and [subagent architecture](../../docs/architecture/subagents.md). No current behavior above implies sandbox confinement, transitive budget inheritance or exactly-once effects.

## Recommended migration matrix

| Current surface | Direct tool? | Proposed Code Mode surface | Migration / caution |
|---|---|---|---|
| `read` | Keep | `h.fs.read` | Same cwd/limits, with a structured text/metadata envelope. Images need artifact/content handling, not a lossy string. |
| `write` | Keep | `h.fs.write` (later gated phase) | Unsafe replay, identical approval/lease rules. Revision preconditions are a proposed improvement, not present merely by wrapping it. |
| `edit` | Keep | `h.fs.edit` (later gated phase) | Preserve exact unique non-overlapping replacement semantics and errors. No second edit engine. |
| `bash` | Keep | `h.exec.bash` (later gated phase) | Explicit escape to the granted execution environment. WASM does not make host shell effects safe. |
| `search_history` | Deprecate in Code Mode profile | `h.history.search` | Best first exclusive move: composition/filtering helps; keep raw-history visibility and substring semantics. Retain compatibility handler/profile until gates pass. |
| `subagent` | Keep initially | `h.agents.start/await/steer/abort` and host-owned audit job | Not an ordinary tool callback; zero-worker parking, ownership, depth and policies must be integrated first. |
| `wait_signal` | Keep initially | Explicit durable wait step / `h.signals.wait` in a future plan | Do not keep a JS process resident for an hours-long wait or promise arbitrary continuation recovery. |
| — | Add `code` | Bounded JS with host capability facade | One provider-visible call/result; separately inspectable inner effects. |
| — | Add `discover` initially | `h.catalog.search/describe` | One service, two access paths; bootstrap does not require full catalogue in context. |

"Exclusive" is a **model-offering/profile decision**, not deletion of the historical tool name from the engine. Old stored calls, replay checks, existing agents and non-Code Mode providers must remain interpretable. Do not rewrite old transcripts. Hide `search_history` by default only after the Code Mode replacement works with read-only children, compaction, forks, cold recovery and all supported provider routes; provide a legacy profile during rollout.

Critically, `agent.tools` cannot remain both "the tiny surface offered to the model" and "the only capabilities it may invoke" once a single `code` tool can reach many functions. Introduce a small explicit **effective capability set**, separate from exposure. Default it from existing policies, deny by default, pin its revision and recheck revocation at dispatch. Read-only children get read/history capabilities even when their model-facing surface becomes `code` + discovery; they never inherit write/bash merely because those functions exist globally.

## Proposed standard library: deliberately small

Use ordinary ECMAScript arrays, objects, strings and JSON for pure computation. Do not invent a helper for every `map`, `filter` or `reduce`. Host API names below are proposed contracts; none are available today.

| Namespace | Initial or later operations | Policy |
|---|---|---|
| `h.catalog` | Initial `search`, `describe` | Authorized, revisioned metadata only; bounded results. |
| `h.history` | Initial `search` | Bound to current visible conversation, not arbitrary session IDs or raw storage callbacks. |
| `h.fs` | Initial bounded `read`; later `write`, `edit`; listing/search only if audit pilot requires them | Route through `H.ExecutionEnv`; no guest-mounted host filesystem. Structured list is preferable to shell parsing when added. |
| `h.exec` | Later `bash` | Same captured cwd, output streaming, timeout, cancellation and unsafe policy as direct tool. No arbitrary process-spawn WASI import. |
| `h.agents` | Later `start`, `await`, `steer`, `abort` | Existing direct-child and depth rules. Persist request IDs before launch; no unrestricted daemon client. |
| `h.jobs` | Later `startAuditMap`, `status`, bounded result pages | Concrete host-owned audit workflow first; not a generic DAG DSL. |
| `h.signals` | Later explicit wait operation in durable jobs | Preserve early-signal and timeout behavior; not raw PubSub or Erlang process messages. |
| `h.output` / artifacts | Bounded emission/reference if the pilot needs large results | Host-generated IDs, access checks, quotas/retention. No arbitrary paths as artifact URLs. |

**Filesystem authority is a separate decision from read-only operation names.** Existing host `read` delegates the host user's read access; it does not confine absolute paths, traversal or symlinks to the session workspace. Simply mirroring it can expose unrelated files or credentials even when no secret is passed in the bridge payload. Phase 0 must choose either explicitly accepted unrestricted delegated reads (with that limitation prominently disclosed), or an enforceable scoped-read capability for Code Mode. The safer initial profile uses supplied immutable input objects or brokered reads from an explicit snapshot/resource set, with path/handle confinement and race tests. Do not silently change the direct tool's contract or claim scoped security merely by supplying `cwd`.

No network, package manager, dynamic module import, Node `fs`/`child_process`, BEAM evaluation, provider credentials, raw LLM HTTP endpoint or arbitrary MCP proxy by default. MCP is currently a [separate proposal](../../docs/architecture/mcp.md), not existing H functionality. Future integration adapters can enter the same catalogue only after authorization and structured-result contracts are defined.

### Results should be useful to code, not just readable prose

Current tool output has `content`, `details`, `is_error`, `diagnostic`. Existing `read` text is formatted for a model, and `details` supplies metadata rather than raw text. Do not parse human-formatted tool strings to reconstruct a structured API. Factor an internal plain-data operation result where necessary, then derive direct-tool text and Code Mode JSON from it. Keep the actual filesystem/edit implementation shared.

Proposed host-call envelope:

```text
{ok: true, value: <bounded JSON>, meta: {truncated, next_cursor?, revision?}}
{ok: false, error: {code, message, retry_class}, meta: {...}}
```

Pick one consistent domain-error convention. Sandbox traps, revocation and cancellation terminate admission; JS `try/catch` must not turn a cancelled job into further permitted work. Treat `retry_class` as a host recommendation requiring coordinator policy, not permission for an unbounded retry loop. `null`, missing values, 64-bit IDs, non-finite numbers, cycles, Unicode and byte buffers need an explicit JSON boundary; stringify IDs when JS number precision would be unsafe.

For images/large results, return bounded metadata plus authorized artifacts or explicit content blocks. A text-only Code Mode response must not silently erase the multimodal behavior of direct `read`. Nothing belongs in private scratch fields that later become searchable transcript data.

## Execution protocol: one scheduler, not a scheduler hidden in a tool

Proposed sequence:

1. Model calls `code` with source, explicit JSON input and optional limits bounded by host policy. Validate source/input bytes and profile availability.
2. Coordinator commits the outer intent with source digest, runtime/catalogue versions, effective capabilities and resource policy. Store source as bounded plain text or an authorized artifact; no live interpreter heap.
3. An evaluator outside commits runs pure JS in the sandbox. Its only effect bridge is a narrow framed request `(run_id, step_id, function_id, arguments)`; identities/fencing are host-assigned or verified.
4. Bridge resolves a function in a trusted registry, validates schema and current capability, and requests coordinator admission. Guest input cannot manufacture a BEAM module or session scope.
5. Coordinator applies inner-call budget, approval, cwd/environment binding and workspace admission. It commits inner effect intent **before** dispatching any external action.
6. Existing execution path runs the operation with `{session_id, incarnation, task_id, attempt_id}` fencing. Coordinator commits the outcome; only then does the evaluator consume the acknowledged result.
7. Code returns a bounded JSON value. Provider receives one outer tool result. Owner UI can inspect the committed inner trace without flooding the model context.

The host bridge is where credentials and runtime handles stay; guest-visible handles are opaque, scope-checked identifiers, not bearer credentials. Do not expose store handles, full daemon RPC or `scan_entries` closures.

### Important current limitations requiring explicit changes

- `Tools.stage_after_tool_settled/7` expects a generation owner and its `tool_task_ids`. Nested task ownership requires specific settlement/abort/recovery handling, not only a new `H.Task.kind` string.
- `Tools.next_tool_spawn_effects/3` has special scheduling for subagents and ordinary calls. A waiting ordinary call can block later ordinary calls. A blanket nested `Promise.all` will not automatically work or preserve ordering.
- `held_leases`/`workspace_waits` are conversation slots. **Initially serialize inner mutating calls in a conversation**. Orchestration must hold no outer workspace lease; a parent waiting for a child on its own workspace otherwise risks deadlock.
- `wait_signal.execute/2` and `subagent.execute/2` reject ordinary worker contexts. Their host facades must use coordinator-owned transitions.
- ReqLLM tool callbacks are marked `managed_by_harness`; provider-native execution must not become a second executor.
- Existing provider context injects missing results and drops orphan tool messages. Store inner traces separately; do not forge assistant tool calls just to make the provider transcript look like a DAG.

### Approvals and budgets

Approving the source of a script is not blanket approval of dynamically computed shell commands. Each effect is checked against the effective policy. The approval UI identifies exact function, normalized arguments and workspace; a future bounded batch approval must bind a concrete manifest/policy revision, not "anything this code later does".

Current `subagent` is non-mutating as a tool, although its child may mutate. Current child creation does not simply inherit the parent's budget/approval policy. Explicitly propagate or narrow policy for Code Mode jobs, test it, and do not infer safety from the current `mutating?` boolean alone.

`agent.budget.max_turns` remains a model-turn count. Add separate limits for total inner calls, concurrent work, output/artifact bytes, JS fuel/memory, wall deadlines, number of items/children and aggregate inference allowance. Admission reservations prevent concurrent children from each assuming the same remaining allowance. Existing turn-boundary elapsed checks are not a sandbox watchdog. Provider retries stay in `Generation`; catalogue `retrying` remains active work and internal task state stays `sleeping`.

## Two execution tiers; do not blur their promises

### Tier 1: bounded non-resumable snippets

Good for local transformation, history aggregation and a few admitted reads. Outer program is **non-replayable**: after a crash, return interrupted and preserve committed child outcomes. Even if every invoked operation is replay-safe, arbitrary JS branching/re-reading may produce a different program trace. No source-from-the-top replay with guessed call-index deduplication.

For the first read-only slice, deny capabilities that need long approvals/waits before starting the evaluator. Later, if an inner operation must park, either explicitly support a tightly bounded live suspension with stated resource cost, or terminate the evaluator and expose the persisted blocked operation for reconciliation. Do not label live suspension "zero-worker durable parking". Automatic continuation after approval requires a concrete continuation design; it is a gate for mutation support, not an implementation detail to hand-wave away.

A safe incremental option is a **prepare/execute split** for dynamic mutation: a short sandbox program computes a bounded explicit effect plan; evaluator exits; H admits/approves/executes that plain-data plan. A subsequent snippet reduces committed results. This sacrifices arbitrary `await write(); ...` ergonomics initially but preserves H's wait semantics. Re-evaluating the planner after an edit requires a new plan/revision, not hidden continuation replay.

### Tier 2: concrete durable jobs

For the audit pilot, persist a manifest, item template, per-item state, stable submissions and reducer inputs. Pure planning/evaluation is ephemeral; H tasks own long waits. On restart, reattach to known child submissions and resume only eligible undispatched items. Do not persist closures or JS promises. Prefer this narrow `audit_map` first over implementing a general workflow interpreter.

A later serializable plan could contain explicit `call`, `wait`, `map-items` and `reduce` operations with fixed data dependencies. Validate node count, dependency acyclicity and version support. This would be new domain design requiring review; it is not justified just to draw a DAG.

## Recovery/cancellation invariants

| Interruption point | Required result |
|---|---|
| Before admitted intent | No external effect; pending work can be reconsidered. |
| Intent committed, effect not known complete | Apply saved and current replay policy. Unsafe remains interrupted even if execution might not have started. |
| External effect happened, result commit lost | Ambiguous; never blindly repeat a write/shell/spawn. Provide evidence and explicit reconciliation. |
| Outcome committed, evaluator dies | Reuse committed evidence for explicit job state; do not rerun arbitrary source. |
| Approval/workspace/signal wait | Persist waiting state/deadline; no workspace lease or evaluator required for a durable job. |
| Cancellation/drain | Stop new admissions, fence late messages, settle/cancel owned work according to existing rules. No hidden new child after outer completion. |
| Capability/runtime version removed | Fail closed with an actionable unsupported/revoked status; no automatic different-runtime substitution. |

An asynchronous subagent `start` may launch a child before its outer result commits; its unsafe interruption policy matters. A completed `start` is not an everlasting cancellation owner. Define whether a Code Mode job owns launched child submissions and implement that relation explicitly; lineage alone is not cancellation authority. Signals are session-scoped, wake one matching waiter, and have bounded deduplication retention—not an unlimited exactly-once ledger.

## History migration is also a visibility review

[`SearchHistory`](../../lib/h/tools/search_history.ex) scans conversation-visible raw entries, including pre-compaction/reset data. It searches readable strings and serialized `kind/data`; ordinary provider projection is narrower. The current explicit exclusion includes user-shell entries not marked for context. Therefore `details` is **not** a private storage area.

Before migrating, define a common model-visible search projection for inner traces and artifacts. Preserve intended raw-history access but exclude non-public/internal fields consistently. Do not expose stored private reasoning, secrets, policy internals or another branch/session through a new catalogue/history helper. Bound scan work as well as result count: today's result limit does not by itself bound total entries scanned.

The migration should retain substring/newest-first behavior, `before_id`, result caps and fork visibility, then separately propose ranked retrieval if needed. A child starts fresh history; it does not gain access to the parent transcript by calling the same function.

## Candidate implementation boundaries (names provisional)

- A Code Mode tool descriptor/profile and pure validated request/result types.
- A small catalogue service shared by discovery and execution registry metadata.
- One runtime owner for the sandbox runner and bridge; no dependency on provider transport.
- Coordinator helpers for admitted inner effects and concrete audit-job transitions, beside existing `Tools`/`Subagents` logic.
- A pure execution-view projection shared by web/terminal transports.

Do not create a new generic scheduler, workflow plugin behaviour, storage engine, vector service, or arbitrary runtime hot-loader. Agree on the native runtime/distribution dependency before adding it. See [implementation gates](07-implementation-plan.md).
