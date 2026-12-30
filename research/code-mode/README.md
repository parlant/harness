# Code Mode for H.app — research and implementation direction

**Research date:** 2026-12-29 UTC

**H baseline:** `d3e3038f47952d7b0ea454d3e1ba75edd15be428`

**Status:** original research/proposal, retained as design input. H now implements live async JavaScript/WASM calls with minimal durable cancellation ownership, not the earlier prepare → execute → reduce plans or durable JavaScript replay. See the [implemented architecture and contract](../../docs/architecture/code-mode.md). Sections below preserve the original recommendations, not current delivery status. The [Roam gap assessment](08-roam-gap-and-exposure.md) and [guidance/exposure implementation prompt](09-guidance-and-exposure-prompt.md) track the next bounded follow-up; proposed user controls are not shipped. Examples in the original research remain illustrative proposals unless explicitly labelled otherwise.

## Recommended direction in one page

Build **a small, provider-neutral composition layer over H's existing execution machinery**, not a second hidden tool scheduler:

1. **Keep direct `read`, `write`, `edit`, `bash`.** Make the same capabilities progressively available to Code Mode, with identical approvals, cwd/lease rules, cancellation and replay policy.
2. **Move `search_history` into Code Mode after a compatibility gate**, as `h.history.search`. Preserve current substring/visibility semantics; retain legacy handling and a non-Code Mode profile. Offering a tool and authorizing a capability become separate concepts.
3. **Keep direct `subagent` and `wait_signal` initially.** They are coordinator-managed parked operations, not ordinary functions that can safely be called from a worker. Integrate them through explicit durable job state before promising arbitrary JS `await` across restarts.
4. **Use JavaScript source with discoverable TS-style contracts.** Spike a trusted QuickJS-in-Wasm runtime in a small external Wasmtime runner. Compare Wasmex before deciding; native dependencies, signing and security-update ownership require explicit approval.
5. **Start discovery with a dependency-free lexical catalogue**, short search cards and exact definition/example lookup. No embeddings, SQLite or vector service. Extract a reusable retrieval library only after a second concrete caller proves the shared boundary.
6. **Separate short snippets from durable jobs.** Snippets are bounded and non-resumable after interruption. The first long-running feature is a concrete per-file `audit_map` job with a frozen manifest, bounded child submissions, evidence and deterministic coverage reduction—not a general workflow framework.
7. **Show an item grid first, then an execution DAG.** Keep dependency edges separate from history ancestry, task ownership, supervision and navigation. Make uncertain effects visibly different from ordinary failures safe to retry.

### Why not simply put all tools behind `eval`?

That bypasses the parts of H that matter: durable intent, approvals, workspace ownership, per-attempt fencing, interruption policy and client-visible execution. WASM constrains guest computation; it does not make an imported host `bash` safe. A script that restarts from its beginning can repeat a completed external action whose outcome was not committed.

### What the audit use case really buys

Code Mode can replace ad hoc **orchestration** with an explicit file manifest, a consistent one-file audit contract and a coverage ledger. It cannot replace semantic model judgment with a JavaScript loop. Existing subagents are a good first per-file inference backend; the benefit is predictable dispatch, bounded context, validated reports and honest coverage—not pretending model calls have disappeared.

## Reading map

| Document | Questions answered |
|---|---|
| [01 · Providers and prior art](01-providers-and-prior-art.md) | Anthropic PTC/search, OpenAI, Gemini, token efficiency, Cloudflare, smolagents, current Pi core/extension/durable/Roam distinctions; tool-calling friction. |
| [02 · BEAM, WASM and language](02-beam-wasm-and-language.md) | Wasmtime, Wasmex, Extism, WAMR, QuickJS/Javy, Lua/Luerl, Python; isolation, async calls, limits, cancellation, macOS and maintenance. |
| [03 · Tools and execution](03-tools-and-execution.md) | Exact H integration seams, migration matrix, standard library, structured output, capabilities, approvals, budgets, parking, recovery and history visibility. |
| [04 · Discovery and scoped retrieval](04-discovery-and-scoped-retrieval.md) | Bootstrap UX, catalogue schema, lexical/BM25 progression, scopes, indexing, budgets, evaluation and extraction into a reusable subproject. |
| [05 · Map/reduce and other uses](05-map-reduce-and-use-cases.md) | Frozen per-file manifest, audit rubric/report, sequential repair versus parallel read-only work, worktree caveats, failures and additional use cases. |
| [06 · Graphs and UI](06-execution-graphs-and-ui.md) | Airflow-inspired grid/graph/source/inspector, dynamic execution, state/actions, paging and web/terminal transport seams. |
| [07 · Implementation plan](07-implementation-plan.md) | Dependency decisions, phased delivery, stop/go gates, test matrix and pilot success criteria. |
| [08 · Roam gap and exposure](08-roam-gap-and-exposure.md) | Current H vs Pi terminal/Roam: capability breadth, mixed exposure, guidance, user controls and the intentional durability difference. |
| [09 · Guidance and exposure implementation prompt](09-guidance-and-exposure-prompt.md) | Copy-paste task for stronger model guidance and proposed CLI/slash/web/API `on` / `only` selection; preserves the compatible default. |
| [Sources and limitations](sources.md) | Primary URLs, immutable code pins, access failures, confidence and what was not measured. |

## Important findings

### Current Pi is a strong reference, not a feature to copy blindly

At the inspected 2026-12-28 revision, Pi has a standalone QuickJS/Wasm runtime, a bundled but initially inactive coding-agent extension, progressive API discovery, and a separate **pi-durable** implementation with journaled deterministic reconstruction and per-inner-effect replay rules. The durable implementation is not serialization of an arbitrary JS stack. This updates the older local Pi research and provides a useful future reference if H later needs ergonomic durable scripting.

Cloudflare's current Code Mode runtime is useful for isolation/discovery patterns, but its inspected recovery path re-executes a call left `executing` after crash. That is incompatible with H's default treatment of ambiguous unsafe effects.

### Provider-native features are not a portable flag

Anthropic PTC has container/caller/continuation rules and remote pending-call deadlines. OpenAI tool search/custom code input uses Responses-specific types. Gemini's documented retrieval is preview **Interactions-only**, not `generateContent`, and server search includes an additional model call. None was established as end-to-end supported by H's current ReqLLM projection. Start with ordinary function-call transport and evaluate native adapters separately.

### Token savings are workload-dependent

Search reduces definitions; Code Mode reduces intermediate data and orchestration. Neither is free. For H's small current surface, the new code/discovery instructions may initially cost more tokens. Compare the entire task—including discovery, source generation, retries, child sessions and output—against direct parallel tools and a purpose-built batch operation. Vendor percentage claims are not H measurements.

### The hardest part is not executing JavaScript

H's current scheduling/settlement assumes generation-owned tool rounds, lease bookkeeping has per-conversation slots, and parking is explicit coordinator behavior. A Code Mode wrapper cannot call tool modules directly and inherit those guarantees. Durable arbitrary JS would add determinism, journaling, async delivery order, divergence and runtime-version problems. The proposed first audit job avoids that scope while delivering the concrete use case.

Read-only is not filesystem confinement: today's host `read` can read beyond the workspace. The first sandbox profile must choose enforceable scoped/snapshot reads or explicitly disclose unrestricted delegated read authority. Similarly, a frozen file list is not a frozen input snapshot, and later serial repairs can invalidate earlier test evidence. The audit plan now makes input coverage, revision-bound verification and final combined-state checks explicit.

### Raw history needs an explicit visibility review

Current history search reads more raw entry data than ordinary provider context, including strings in tool `details`. Those fields are not a private scratch area. Code Mode traces/artifacts must have explicit model/client visibility rules before they become searchable; do not broaden access to other branches, parent sessions, private/internal fields or credentials.

## Open decisions before implementation

- Is external runtime crash containment enough, or must the runner also be OS-confined against native runtime escape?
- Is JS the accepted first language after a bounded model/runtime comparison?
- Which runtime/build/signing dependency and security-update owner can H support?
- Is the first effectful UX a prepare/execute plan, or is arbitrary durable `await` a requirement worth a larger design?
- What aggregate delegated inference and output budgets should the audit pilot expose?
- Which second retrieval consumer would justify a standalone subproject?

The recommended next step is **Phase 0/1 contracts and catalogue evaluation in parallel with a disposable pure-runtime spike**. Do not remove existing tools or add production runtime dependencies before those decisions and tests.

## Research limits / validation

This work inspected local code and public primary documentation/source. It did not build/run upstream runtimes, execute fetched code, invoke paid models, benchmark token savings, or validate signed release behavior. No Elixir/Rust/JS production files or dependencies were changed, so application formatting/compile/test suites were not run for this documentation-only change. Local Markdown links and whitespace are checked separately. See [sources](sources.md) for precise caveats; implementation completion still requires H's normal formatting, warnings-as-errors compilation and relevant `--no-start` tests.
