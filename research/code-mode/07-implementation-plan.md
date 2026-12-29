# Staged implementation plan and decision gates

**Status: proposed follow-up work. No implementation or dependency approval is implied.** Read [architecture](../../docs/architecture.md), the Elixir skill, [OTP rules](../../usage-rules/elixir-otp.md), and [style guides](../style-guides/README.md) before implementation. This research changes Markdown only.

## Decisions recommended now

1. Provider-neutral Code Mode first; ordinary function-call transport, not hosted PTC dependency.
2. JavaScript source with TS-style discoverable contracts; fixed interpreter, not arbitrary modules/packages.
3. External Wasmtime + QuickJS-in-Wasm spike, Wasmex comparator; choose only after resource/packaging evidence and dependency agreement.
4. Pure/lexical dependency-free function catalogue first; no embeddings/vector database/SQLite.
5. Keep `read/write/edit/bash`; mirror them progressively through the same admission path. Move history to Code Mode only after compatibility/security gates.
6. Keep direct subagent/signal tools initially. Long waits and the audit map are H-owned durable jobs, not indefinitely suspended JS.
7. Default arbitrary snippets to non-resumable/unsafe on interruption. Explicit job state can resume under its own per-effect policy.
8. Item table/grid first, graph as a separate bounded dependency projection—not a rewrite of history ancestry.

## Decisions requiring owner agreement

| Question | Recommended default | Why it remains a decision |
|---|---|---|
| Native dependency/distribution | Optional external runner, patched supported Wasmtime line | Bundle size, signing, supported OS/architectures and maintenance owner. |
| Threat model | Untrusted source under finite capabilities; external crash containment | Protection from native runtime escape requires an additional OS isolation strategy. |
| Language ergonomics | Plain JS, sequential short calls first | Async bridge/job-queue behavior needs a working prototype; Lua may win footprint tests. |
| Effectful snippet UX | Explicit prepare/execute plan before durable arbitrary `await` | Approvals/parking without a live continuation are a substantial design choice. |
| Audit job execution | Read-only parallel audit then serial repair | Parallel repairs require worktree provisioning and conflict handling. |
| Capability policy | Separate exposure from authority; explicit child narrowing | Current tool selection and child budget/approval behavior cannot simply be inherited by assumption. |
| Durable code replay | Defer | Pi demonstrates an approach, but determinism/journaling/version migration expands scope materially. |
| Retrieval extraction | Internal first, separate library after second real caller | Avoid a generic framework before concrete reuse exists. |

## Delivery dependencies (phase numbers are not a mandatory serial queue)

Catalogue/contracts and the pure runtime spike can proceed independently. A read-only audit experiment needs Phase 3's read/visibility boundary plus durable child admission/settlement, explicit child policies and aggregate budget accounting. It **does not require** general write/bash plans, signal integration or all of Phase 4. Split those shared child-lifecycle prerequisites into the audit slice; run Phase 5's read-only pilot as soon as they pass. Serial repair then depends on the relevant effect/approval/recovery gates from Phase 4. UI summaries can accompany each slice. This keeps the primary use case from waiting for a general effectful scripting system.

## Phase 0 — Baselines and contracts (no runtime dependency)

Deliver:

- Golden corpus of catalogue tasks/queries and a fixture audit repository.
- Proposed capability record and structured results for read/history, including error/truncation semantics.
- Explicit visibility policy for provider context, history search, trace and artifacts.
- Filesystem authority decision: supplied immutable resources/scoped reads versus explicitly accepted host-user-wide reads. Include traversal, symlink/race and unrelated-file/credential-access tests for any confinement claim.
- Audit consistency decision: immutable snapshot including authorized dirty inputs/dependencies/instructions, or explicitly weaker live-workspace evidence; a fixed manifest alone is insufficient.
- Baseline token/latency/quality measurements: current tools, direct parallel calls, simple batch operation and proposed Code Mode.
- Provider matrix by actual H route, not brand name; identify what ReqLLM 1.33.0 preserves and what would require adapter changes.

Gate: agreement on authority, interrupted-work behavior and success metrics. No promise of savings yet.

## Phase 1 — Catalogue and discovery pilot

Deliver a small generated catalogue backed by shared schemas/host-owned metadata and pure lexical search. Start with a scan if sufficient. Search cards and exact `describe` have byte/count budgets, revisions and authorized scopes. Validate every checked-in example against contracts.

Gate:

- Exact symbol/name queries select correct version.
- Held-out relevance beats or matches substring/list baseline at the chosen corpus size.
- No unavailable-capability or cross-scope leakage.
- Complete JSON responses under output budgets; rebuild/version failure behavior tested.
- No persistent index required for correctness; authoritative source can rebuild cache.

Do not remove `search_history` yet. Catalogue discovery can be tested independently of WASM.

## Phase 2 — Isolated pure Code Mode spike

Use a separate disposable prototype/build location; no production dependency until selection review. Compare external Wasmtime and Wasmex with the same trusted interpreter/source fixtures. Optional Luerl comparison only if Lua is a genuine product candidate.

Gate:

- Pure JSON input/output, no ambient authority.
- Limits cover compilation/initialization and execution.
- Infinite loop/stack/allocation/output/promise-job abuse terminates without daemon failure.
- Callback-free cancellation, owner disconnect and actual runner reaping bounded.
- Global admission slots retained until cleanup; no unbounded mailbox/queue.
- Reproducible runtime/interpreter artifacts, license inventory and supported patch line.
- Exact signed macOS release path validated, not only development execution.

Measurements: cold/warm startup, source compile cost, RSS, CPU, throughput, daemon responsiveness, bundle size and cancellation/reaping latency. Set production numeric thresholds from this evidence.

## Phase 3 — Admitted read-only host calls

Deliver a narrow coordinator bridge, one outstanding call initially, structured read/history results, and one outer provider call/result with separate inner trace. Audit settlement/abort/recovery paths before adding nested ownership.

Gate:

- Every call validates symbol, schema, capability scope, limits and attempt identity.
- Unknown/denied names never resolve to dynamic atoms/modules.
- Callback never-reply/crash/cancel/stale-response cases release resources correctly.
- History forks, compaction/reset, read-only children and exclusions match the approved visibility contract.
- Interrupted source is not replayed; persisted results remain inspectable.
- No full store/raw daemon credential in guest or client payload.
- Provider fake fixtures pair exactly one outer call/result; no orphan nested tool messages.

Expose opt-in Code Mode. Direct tools remain the fallback. Only after these pass should the Code Mode profile hide `search_history`; keep legacy tool handling and profile compatibility.

## Phase 4 — Controlled effects and parked operations

Before adding arbitrary nested write/bash, choose the continuation contract. Recommended first effectful path: sandbox builds a bounded explicit plan, exits, H approves/executes the plan, then a later bounded reducer consumes results. Do not promise transparent `await` recovery unless a separate journaled continuation design is approved.

Gate:

- Per-inner-effect approvals with exact arguments; no blanket script approval.
- No parent lease; initially serialized mutating effects per conversation.
- Same canonical cwd/environment rules as direct tools; no narrower-root lease bypass.
- Capability revocation rechecked; read-only children cannot escalate.
- Call/output/fan-out deadlines and aggregate budgets independent of model turn count.
- Fake unsafe-effect counter remains one across ambiguous crash tests.
- Parked approval/workspace/signal states hold zero evaluators/workers/leases where promised.
- Cooperative drain stops admission, lets eligible active work settle, and leaves pending work durable.

Use current execution environments and cancellation machinery; do not create an alternate shell/file path. Host execution remains privileged delegated execution, not WASM confinement.

## Phase 5 — Concrete audit map job

Deliver frozen manifest, item state, fixed rubric, existing subagent-based inference, report validation and deterministic coverage reducer. First parallel mode is read-only audit; first repair mode is serial.

Gate:

- Every manifest item ends with evidence-backed status; missing/duplicate/stale/truncated reports cannot count as completed audit contracts. Record input coverage and mandatory rubric dispositions; semantic quality remains separately evaluated.
- Verification references resolve committed host executions bound to command/environment/item/revision; old passes and no-tests-selected cannot verify a repair.
- Every repair strategy invalidates stale earlier evidence and verifies the final combined state, or clearly reports incomplete verification.
- Child identities/request IDs persisted before dispatch; restart reattaches instead of respawning.
- Parent/child policy and cost accounting explicit; no hidden second provider client.
- Empty manifests, changed files, failed tests, malformed reports and budget exhaustion have clear outcomes.
- Cancellation ownership distinct from child lineage/asynchronous launch receipts.
- Parallel worktree repair deferred until provisioning, shared-resource conflicts and merge preconditions are implemented/tested.

This is the user's primary value demonstration. Do not block it on arbitrary durable JS, a general graph DSL or a vector database.

## Phase 6 — Execution views

Deliver common authorized execution summary/pages, grid/table, source/evidence inspector, then collapsed dependency graph. Support both web backends and a compact terminal view. Keep client cursor/layout state out of durable task records.

Gate:

- Snapshot/reconnect/cursor behavior consistent with committed events.
- Large maps lazy/paged; no whole-log LiveView assigns.
- Waiting/retrying/interrupted states accurate; uncertainty never disguised as failure safe to retry.
- Actions operate on validated task ownership; graph layout does not define cancellation.
- No generated HTML/script execution or raw private checkpoints in payloads.

## Phase 7 — Measure, then widen

Consider only after pilot evidence:

- More standard-library operations or integration adapters.
- A reusable dependency-free retrieval subproject after a second caller.
- Optional provider-native search or raw custom-code formats with full wire/history/usage tests.
- Python for a measured package-driven workload.
- Durable deterministic JS replay inspired by Pi, with a separate design review and divergence/migration/crash suite.
- Isolated parallel repairs and richer DAG views.

Each is independently optional; none should be silently bundled into the first Code Mode feature.

## Test matrix required before durability claims

| Area | Cases |
|---|---|
| Pure/runtime | Loops, recursion, memory, parse/init limits, output flood, malformed data, job queue loops, native crash and owner death. |
| Host broker | Denied names, oversize args/results, stale/duplicate replies, callback hang/crash, per-call deadlines, revoked capabilities, queue saturation. |
| Persistence | Before intent; after intent/before dispatch; after external effect/before outcome; after outcome/before guest delivery; torn tail and VM restart. |
| Recovery | No arbitrary source replay; safe operations respect snapshot caveats; unsafe ambiguous work stays interrupted; missing runtime/catalogue version fails closed. |
| Waits | Approval, workspace, signal early/late/timeout, subagent settlement, restart, zero-worker/lease invariant. |
| Ownership | Targeted abort, sibling progress, async start ambiguity, no orphan new work after cancellation, no lineage-derived authority. |
| Policy | Read-only child through Code Mode, per-effect approval, nested limits, aggregate inference accounting, no transport/provider-policy bypass. |
| History | Fork cutoff, pre-compaction/reset, current exclusions, internal/private fields, bounded scanning, no sibling/parent transcript leak. |
| Provider | Ordinary portable envelope across fake provider fixtures; native features separately preserve caller/search/signature metadata and usage. |
| UI | InVM/HTTP parity, reconnect/gaps, ephemeral versus committed, stable IDs, bounded pages, accessible states, safe retry actions. |
| Release | Signing/notarization/quarantine, architectures, cleanup, upgrades, runtime provenance, no credential/fd inheritance. |

Use fake providers, disposable stores/workspaces, controlled effect stubs and only necessary supervised children. No real account stores, paid calls or uncontrolled shell effects in tests. Follow H's existing suites: [tool recovery](../../test/h/tool_crash_recovery_test.exs), [VM restart](../../test/h/vm_restart_test.exs), [approvals/signals](../../test/h/approval_and_signals_vm_restart_test.exs), [subagents](../../test/h/subagent_recovery_test.exs), [budgets/abort](../../test/h/run_budget_and_task_abort_test.exs), [drain](../../test/h/daemon_drain_test.exs).

Implementation completion requires `mix format`, `mix compile --warnings-as-errors`, and relevant `mix test` (default `--no-start`), with an agent-owned unique `/private/tmp` build path on macOS, plus runner-specific tests/build checks. Read the required Elixir skill before editing `.ex/.exs`. This Markdown-only research did not run builds/tests or claim those suites pass.

## Definition of pilot success

The pilot is successful if a user can request a complete test audit, see an explicit manifest and per-file progress, inspect evidence/changes, stop or approve bounded work, and recover honestly from interruption—while using fewer unnecessary orchestration turns **without sacrificing coverage, authority boundaries or result quality**.

Token reduction alone, a sandbox demo alone, or a pretty DAG alone is not sufficient.
