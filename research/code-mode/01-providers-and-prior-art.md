# Provider guidance and existing Code Mode implementations

**Status: research and recommendations; not H functionality.** Checked 2026-12-29. Upstream documentation is mutable; pinned source links and access notes are in [sources](sources.md). No paid model calls or upstream code execution were used. Provider model/endpoint availability must be rechecked when implementation begins.

## Executive answer

Use **client-managed, provider-neutral Code Mode** first: an ordinary `code` function takes a source string, H executes it in its own sandbox, and all host operations go through H's coordinator. A small `discover` surface supplies contracts on demand. This works conceptually with any provider capable of ordinary function calls and JavaScript generation; actual quality needs evaluation per model.

Provider-native features can later optimize discovery or raw-code input, but they are not interchangeable. Anthropic PTC is a substantial remote execution/continuation protocol. OpenAI Code Interpreter and Gemini code execution are not automatically bridges to H's local tools. H's current ReqLLM projection has not been shown to support the new wire types or their recovery/accounting obligations.

## Distinguish the mechanisms

| Mechanism | Benefit | Not provided automatically |
|---|---|---|
| Direct function calls | Strong per-call schema and visible execution | One inference round per function: independent calls can already be returned together. |
| Tool discovery/deferred definitions | Smaller initial definition surface | Sandbox, authorization or result filtering. |
| Client-managed Code Mode | Code loops/joins/filters intermediate results before returning to the model | Durable interpreter continuation or safe host authority. |
| Hosted code execution | Provider runs code against its container/files | Ability to call arbitrary client-local functions. |
| Programmatic tool calling | Generated program can suspend for client tool results without an inference pass per result | Zero network round trips or safe automatic retry of effects. |
| Durable code execution | Explicit resumption/journal/plan protocol | Exactly-once external actions. |
| MCP | Tool metadata/invocation transport | Code Mode, trustworthy annotations, or replay policy. |

## 1. Anthropic

Sources: [P1–P4, E1–E2](sources.md).

### Programmatic tool calling (PTC)

The current guide describes Claude writing **Python** in an Anthropic code-execution container. A generated function call pauses Python and yields a client `tool_use`; H would execute the requested tool and send its result; Python resumes without Claude reasoning over each intermediate result. Thus it reduces **inference passes**, not necessarily HTTP continuations or external calls.

The documented API uses a versioned code-execution tool and eligible tools' `allowed_callers`. At inspection, the guide accepted `code_execution_20260120` and `code_execution_20260521` caller values, while returned caller tags used `code_execution_20260120`. These are version-specific **Anthropic fields, not accepted H configuration**.

Important contract details:

- Programmatic functions are async Python functions taking one argument dictionary and returning a string; structured JSON needs parsing.
- Tool blocks carry `caller` metadata.
- A continuation with pending programmatic calls must carry the returned container ID.
- Its user message must contain only `tool_result` blocks, and programmatic results must be text.
- `allowed_callers` is guidance, **not an authorization boundary**; the guide warns that clients must still handle direct calls.
- At this snapshot, strict programmatic tools, recursive input schemas, forced specific programmatic tool choice and `disable_parallel_tool_use: true` have restrictions. Hosted MCP-connector tools cannot be called programmatically; computer/browser tools are direct-only.
- Containers expire 30 days after creation, with inactivity checkpoint/restore. Pending client calls have roughly a four-minute timeout measured from the call, and the guide describes model retry behavior afterward.

For H, long owner approvals do not fit transparently into the pending-call window. A provider retry must not authorize repeating an ambiguous write/shell/spawn. H would need caller/container persistence, typed response blocks, continuation rules, remote expiry handling, multimodal fallbacks and independent effect deduplication/reconciliation. Container data handling also matters: **outside model context is not outside provider infrastructure**.

### Tool search

The guide documents regex and BM25 search tools, `defer_loading: true`, up to 10,000 deferred definitions, and five search results by default. Definitions are still supplied in the request; deferral changes what enters model context. Custom search can return `tool_reference` blocks, but referenced definitions must still be in the top-level inventory. Relevant assistant blocks/inventory must survive subsequent requests.

Guidance: keep the most-used three to five tools eager; namespace large services clearly; use search when definitions or selection errors justify it. Deferred individual tools have cache-control constraints. Loaded definitions still count as input even when search is not separately metered.

Anthropic also recommends sufficiently detailed descriptions (often several sentences): purpose, when to use, parameter meaning and limitations. The correct efficiency pattern is **short cards, detailed contracts on demand**, not deleting essential semantics.

## 2. OpenAI

Sources: [P5–P7](sources.md).

### Tool search

The current Responses guide documents tool search for GPT-5.4 and later, with hosted and client-executed forms. Client execution receives `tool_search_call` and returns `tool_search_output`.

Differences from Anthropic:

- Namespaces/MCP servers are encouraged for grouping.
- Individually deferred functions still expose name/description initially; mostly the schema is deferred.
- Namespaces expose a high-level description instead of all contained function descriptions; the guide suggests fewer than ten functions per namespace.
- Advanced client search can return definitions not present in the initial request.
- Loaded definitions append to context for cache-prefix stability.
- Manually maintained histories must retain search call/output items in order.

Responses, Agents API, Chat Completions and managed Codex are not equivalent transports. Support in one is not support in every H OpenAI-compatible route.

### Custom code tools and Code Interpreter

Custom tools can take arbitrary string inputs and optionally grammar constraints. That can avoid JSON-escaping source, but the client still executes it. A normal `{source: string}` function is the more portable baseline; raw custom input is an adapter optimization.

The function-calling guide recommends clear contracts, fewer than twenty initially available functions as a soft target, strict ordinary schemas, and moving known arguments/deterministic combinations into application code. Strict ordinary schemas here do not imply Anthropic PTC's restrictions are identical.

Code Interpreter is hosted computation with files/containers. The inspected guide treats containers as ephemeral and says they expire after twenty minutes of inactivity. It did **not** establish an Anthropic-style bridge letting hosted Python call arbitrary H functions. Do not equate the two features.

## 3. Gemini

Sources: [P8–P10](sources.md).

The function-calling guide documents parallel/compositional calls and preserving thought signatures, with a recommended active set around ten to twenty tools. Python SDK automatic function calling is an **application-side execute/result/new-model-call loop**, not generated-program orchestration without intermediate inference.

The tool-retrieval guide makes an important boundary explicit:

- Preview, `v1beta`, **Interactions API only**.
- **Not supported by `generateContent`.**
- Server retrieval uses `tool_search`/`defer_loading`; client retrieval is separate and cannot be combined with server retrieval in the same request.
- Loaded definitions remain in context; search steps/signatures must be preserved in stateless history.
- Deferred tools initially still contribute name/short description.
- Each server-side search triggers an additional model call inside the request, with input accounted in `total_tool_use_tokens`.
- Shrinking a prompt can move it below implicit-cache eligibility thresholds.

This means repeated search may cost more than static definitions. A similarly named field across providers is not a portable abstraction by itself.

Gemini hosted Python has a predefined library set, no arbitrary package installation and a documented thirty-second execution limit. Combining code execution and function calling in one request does not prove that hosted Python can call any client function. Billing must be checked against actual usage fields for the chosen endpoint/model, not inferred from "no additional code-execution charge".

## 4. Cloudflare

Sources: [E3–E5](sources.md).

The original 2025 Code Mode design transforms MCP schemas into TypeScript declarations, asks for code, runs JavaScript in an isolated Worker, and mediates calls in the credential-holding host. The original implementation loaded the **whole generated API** into context: one visible tool did not mean a small prompt.

The 2026 Cloudflare API design introduces `search()` over the API description and `execute()` over actual API calls. Its roughly 1,000 initial tokens for 2,500+ endpoints claim concerns initial surface size, not end-to-end search/code/results/corrections.

At Agents revision `1e22659ab14a52762165c66f8b21deb13259fdd1`:

- Code Mode remains labelled experimental.
- Executable code is JS; TS declarations are documentation.
- `globalOutbound` defaults to `null`; host-side dispatch still needs its own authority policy.
- Simple `createCodeTool` excludes approval-requiring tools rather than providing a durable pause; separate runtime/connectors add approval and resumption.
- The durable runtime uses abort-and-replay with recorded calls and divergence checks, and recommends sequential connector calls where pausing/replay order matters.
- **A call left `executing` after crash is re-executed by the inspected runtime.** This can duplicate an externally completed action with an uncommitted outcome and conflicts with H's unsafe-effect rule.
- Connector `revert` is compensation, not a universal transactional rollback.

Borrow the capability separation, discovery shape and structured output. Do not copy the recovery default.

## 5. Hugging Face smolagents

Sources: [E6](sources.md).

`CodeAgent` generates Python action snippets that invoke tools and transform results. It supports multiple model backends and executor choices. Local execution is the default; alternatives include remote/container executors. The local AST interpreter has import/operation restrictions but the project's security guide explicitly warns it is not complete isolation.

This is a good example of code-as-action with an executor boundary, not a drop-in secure or durable H subsystem. Printing every intermediate object puts it straight back into model observations and loses much of the benefit.

Its cited research claims about 30% fewer steps/model calls are not 30% fewer tokens or 30% lower bills on H's workload.

## 6. Pi: what it actually does now

Sources: [E7–E11](sources.md). Pi revision inspected: `d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb` (2026-12-28). The old `badlogic/pi-mono` API URL redirects to `earendil-works/pi`. Existing local [Pi research](../mario-zechner-pi-durable-sources-and-beam-comparison.md) is useful history but predates some current details.

### Layers, not a single feature

| Layer | Observed behavior |
|---|---|
| Agent core | Agent loop/tool execution; example explicitly installs Code Mode, not implicit on every Agent. |
| Coding-agent extension | Bundled by CLI, `defaultActive: false`; SDK explicitly installs factory; MCP integration can activate it. Defaults still include direct `read`, `bash`, `edit`, `write`. |
| Standalone `pi-codemode` | QuickJS compiled to WASM; host-injected tools/globals; no ambient network/files/process/timers; **persists nothing itself**. |
| pi-durable extension | Journaled deterministic script reconstruction, nested tasks, parking and effect-specific replay. |
| Roam plugin | Application-level settings/permissions and UI integration, not evidence that every terminal/core mode has the same policy. |

The coding-agent guide exposes JS `tools.<name>(args)`, discovery via `api(...)`, search/namespaces/descriptions, `inlineBudget` default zero, and `on` versus `only` modes (retain direct tools versus hide them). Tools may declare structured results; output bounds and full-output files are explicit. `store`/`load` state is persisted through successful entries with branch awareness, not arbitrary in-flight script recovery.

The standalone package warns that generated declarations do not validate host arguments, heavy computation is slower than V8, and cancellation being reported is not necessarily underlying-worker exit. Retaining capacity until actual cleanup is directly relevant to H's runner admission.

### Pi's durable design is a serious reference—but a larger scope

The current durable extension stores initial execution data, uses virtual time/seeded randomness, journals delivered results, assigns keyed nested tasks and checks fingerprints/versions/divergence. It can park when outstanding nested calls are parked. It reconstructs a deterministic program by replaying computation and supplying journaled results; it does **not** serialize arbitrary JS stacks.

Nested unsafe effects retain their interruption policy. The inspected restart test asserts that an unsafe effect interrupted after occurrence is not executed again. This research inspected source/tests, **did not run them or independently certify the guarantee**.

For H, this demonstrates that durable script replay is possible with a designed protocol, not that it is a small wrapper around `eval`. H should first choose between bounded non-resumable snippets and a concrete durable audit job. If users later require arbitrary ergonomic durable JS, a separate design must address deterministic APIs, async result order, version migration, divergence and every crash boundary. Pi is the strongest reference among those inspected for that future work.

## 7. Token efficiency: measure the whole task

| Published claim | Scope / caveat |
|---|---|
| Anthropic MCP article: 150,000 → 2,000 tokens (98.7%) | Progressive-loading example, not universal end-to-end reduction. |
| Anthropic advanced-tool article: 37% reduction | Historical internal complex-research evaluation. |
| Current Anthropic PTC guide: roughly 38% lower billed input, unchanged accuracy | Vendor 75-tool project-management evaluation. |
| Same guide: roughly 8% higher cost, unchanged sequential benchmark scores | Evidence that PTC can lose when the model must judge every step. |
| Cloudflare: about 1,000 initial tokens for thousands of endpoints | Initial surface only; excludes discovery results and generated code. |
| smolagents: 30% fewer steps | Model steps, not total tokens/cost or H quality. |

Include static definitions, discovery, generated source, cached/uncached input, logs, output artifacts returned to the model, repair attempts, sandbox cost, hidden hosted model calls, latency and correctness. Compare against parallel direct calls and a purpose-built batch tool—not only a deliberately inefficient one-call-per-turn baseline.

For H's seven tools, adding a code tool, discovery and instructions can increase prompt size. Expected wins are repeated loops, joins, local filtering, bounded bulk inspection and reduced parent-agent bookkeeping. A per-file semantic audit still incurs model judgment; Code Mode mainly makes its coverage/scheduling systematic.

## 8. Difficulties and mitigations

| Difficulty | H mitigation |
|---|---|
| Model chooses direct tool or code inconsistently | Stable policy: direct for one simple action; code for meaningful composition. Keep paired examples, test route choice. |
| Giant declarations merely replace giant tool schemas | Search cards → exact describe → invoke; low inline budget; versioned catalogue. |
| Hallucinated function/signature | Shared schemas, exact IDs, host validation; compact actionable errors; no fallback to arbitrary `eval`/shell. |
| Large output still floods context | Explicit return projection, host output caps, authorized artifacts, truncation metadata. |
| Code syntax/debugging consumes savings | Small JS dialect, complete examples, short snippets, per-model evaluation and direct-tool escape hatch. |
| One script masks dangerous inner effects | Per-effect capabilities/approval, host-owned trace, aggregate limits. |
| Async fan-out overwhelms tools | Host admission limits; sequential first; `Promise.all` does not bypass quotas. |
| Long approvals/signals require suspension | Non-resumable snippets versus explicit durable jobs; no hidden full-source replay. |
| Prompt injection from docs/results | Treat content as data, finite capability set, no instruction-bearing HTML execution or ambient networking. |
| Read-only tool surface accidentally gains write | Separate offered surface from authorized capability set; deny by default at dispatch. |
| Provider history loses native metadata | Adapter conformance tests for typed blocks, tool IDs, signatures, usage and continuation before native enablement. |
| Model needs intermediate judgment | Split the operation; do not code-loop past a genuine inference/approval boundary. |

## Example: useful code, not just another syntax

Illustrative proposed H API, read-only phase:

```javascript
const terms = ["workspace lease", "approval", "interrupted"];
const seen = new Map();
for (const query of terms) {
  const page = await h.history.search({query, limit: 5});
  for (const match of page.matches) seen.set(match.id, match);
}
return {evidence: [...seen.values()].slice(0, 10)};
```

This deduplicates results before returning them to the model. The host still caps scan work, output and total calls; the model sees citations/snippets, not an unrestricted raw store. Repeated known workflows may instead deserve one explicit batch operation. Code Mode is useful when composition varies, not because every task must be written as code.

## H adapter conclusion

[`H.Context`](../../lib/h/context.ex) currently projects ordinary name/description/parameter-schema tools and builds ReqLLM tool values; callbacks remain harness-managed. The checkout pins ReqLLM 1.33.0. No evidence here establishes end-to-end support for Anthropic PTC/deferred references, OpenAI Responses search/custom formats, or Gemini Interactions retrieval. Passing provider options is not enough: response blocks, history replay, cancellation, recovery, multimodal results and usage all need support.

Start portable. Consider native search/custom source transport only behind a capability matrix keyed by provider **and endpoint/model**, with fake wire fixtures and explicit fallback. Do not silently route managed-account or named-compatible traffic through a different API to obtain a feature.
