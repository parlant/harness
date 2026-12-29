# Source ledger and research limits

Research checked **2026-12-29 UTC**. H baseline: **`d3e3038f47952d7b0ea454d3e1ba75edd15be428`**. Local links throughout this directory refer to that checkout's inspected behavior; later changes may invalidate details.

## Method and confidence

- Read H architecture, tool/coordinator/provider/history/UI source and relevant prior Pi research.
- Fetched public primary documentation and source through bounded HTTP requests (timeouts/response caps). Upstream source was read as text, **not executed**.
- Pinned GitHub revisions below are research snapshots, not dependency selections. Mutable provider documentation was checked on the date above; endpoints, supported models, protocol versions and billing can change.
- Source inspection establishes what code/docs say. It does not certify security, prove tests pass, benchmark performance or establish actual model quality.
- No production code, dependencies, account stores, paid provider calls or app startup were used. No downloaded full vendor documentation corpus is checked into this directory; summaries and links keep it reviewable.
- Numerical provider claims are attributed vendor/research claims, not H measurements. Proposed limits/benchmarks elsewhere are explicitly proposals.

## Provider sources

### P1 — Anthropic programmatic tool calling

- [Current PTC guide](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling): Python/client-tool continuation, caller metadata, limitations, container lifetime, pending-call timeout and benchmark caveats.
- [SDK ToolParam](https://github.com/anthropics/anthropic-sdk-python/blob/d95e7cfb36b3e0096bb969283ec6e069e849c8b1/src/anthropic/types/tool_param.py) and [ToolUseBlock](https://github.com/anthropics/anthropic-sdk-python/blob/d95e7cfb36b3e0096bb969283ec6e069e849c8b1/src/anthropic/types/tool_use_block.py), revision dated 2026-12-22: corroborating request/caller types, not proof of H support.

### P2 — Anthropic tool search

- [Tool search guide](https://platform.claude.com/docs/en/agents-and-tools/tool-use/tool-search-tool): regex/BM25, deferred definitions, tool references, cache/history rules and limits.

### P3 — Anthropic code execution

- [Code-execution guide](https://platform.claude.com/docs/en/agents-and-tools/tool-use/code-execution-tool): hosted environment, retention and execution lifecycle.

### P4 — Anthropic tool design

- [Implement tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/implement-tool-use): meaningful detailed descriptions and schema guidance.

### P5 — OpenAI tool search

- [Tool-search guide](https://developers.openai.com/api/docs/guides/tools-tool-search): Responses versus other APIs, namespaces, hosted/client discovery, history/cache behavior.
- [SDK ToolSearchToolParam](https://github.com/openai/openai-python/blob/a44f21b02af2982727e5fa7b58f3be820e58115c/src/openai/types/responses/tool_search_tool_param.py), revision dated 2026-12-29: `server`/`client` execution type.

### P6 — OpenAI function/custom tools

- [Function-calling guide](https://developers.openai.com/api/docs/guides/function-calling), especially custom tools: string/grammar input, strict schema guidance and active tool-count advice.

### P7 — OpenAI hosted code

- [Code Interpreter](https://developers.openai.com/api/docs/guides/tools-code-interpreter): ephemeral containers and file-based computation; not evidence of arbitrary client-function bridging.

### P8 — Gemini function calling

- [Function-calling guide](https://aistudio.google.com/docs/function-calling): parallel/compositional calls and thought signatures.
- [Python SDK README](https://github.com/googleapis/python-genai/blob/5a43de52539bab3b6538cc8fcfe3eb1ffe691923/README.md) and [models.py](https://github.com/googleapis/python-genai/blob/5a43de52539bab3b6538cc8fcfe3eb1ffe691923/google/genai/models.py), revision dated 2026-12-28: application-side automatic function-call loop.

### P9 — Gemini retrieval

- [Tool-retrieval guide](https://aistudio.google.com/docs/tool-retrieval): preview Interactions-only scope, `generateContent` exclusion, loaded-tool history and search token accounting.

### P10 — Gemini hosted code

- [Code-execution guide](https://aistudio.google.com/docs/code-execution): Python runtime/library limits and accounting caveats.

## Existing Code Mode designs

### E1 — Anthropic MCP code execution

- [Code execution with MCP](https://www.anthropic.com/research/code-execution-with-mcp), 2025-11-04: progressive loading, filtering, 150k→2k-token example. Illustrative scenario, not a universal saving.

### E2 — Anthropic advanced tool use

- [Advanced tool use](https://www.anthropic.com/research/advanced-tool-use), 2025-11-24: discovery/PTC motivation and historical evaluation claims.

### E3 — Cloudflare original design

- [Code Mode](https://blog.cloudflare.com/code-mode/), 2025-09-26: generated type declarations, isolated Worker and credential-holding host bridge.

### E4 — Cloudflare search/execute

- [Code Mode for Cloudflare API](https://blog.cloudflare.com/code-mode-mcp/), 2026-02-20: search/execute over thousands of endpoints, initial-token claim.

### E5 — Cloudflare implementation

Revision **`1e22659ab14a52762165c66f8b21deb13259fdd1`**, dated 2026-12-24:

- [Code Mode README](https://github.com/cloudflare/agents/blob/1e22659ab14a52762165c66f8b21deb13259fdd1/packages/codemode/README.md).
- [Executor](https://github.com/cloudflare/agents/blob/1e22659ab14a52762165c66f8b21deb13259fdd1/packages/codemode/src/executor.ts).
- [Runtime design](https://github.com/cloudflare/agents/blob/1e22659ab14a52762165c66f8b21deb13259fdd1/docs/codemode/runtime.md).
- [Runtime recovery implementation](https://github.com/cloudflare/agents/blob/1e22659ab14a52762165c66f8b21deb13259fdd1/packages/codemode/src/runtime.ts#L481): re-execution of calls left `executing` is not compatible with H's unsafe interruption policy.
- [Mutable API reference](https://developers.cloudflare.com/agents/tools/codemode/api-reference/).

### E6 — smolagents

Revision **`e31bf18292d54d7708759a6b026f88f7cf06b6cc`**, dated 2026-12-24:

- [README](https://github.com/huggingface/smolagents/blob/e31bf18292d54d7708759a6b026f88f7cf06b6cc/README.md).
- [Agents implementation](https://github.com/huggingface/smolagents/blob/e31bf18292d54d7708759a6b026f88f7cf06b6cc/src/smolagents/agents.py).
- [Local Python executor](https://github.com/huggingface/smolagents/blob/e31bf18292d54d7708759a6b026f88f7cf06b6cc/src/smolagents/local_python_executor.py).
- [Security guide](https://huggingface.co/docs/smolagents/en/tutorials/secure_code_execution): restricted AST execution is not complete isolation.

### E7 — Pi agent core

Pi revision **`d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb`**, dated 2026-12-28, applies to E7–E11:

- [Core README](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/agent/README.md).
- [Explicit MCP Code Mode example](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/agent/examples/mcp-codemode/main.ts).

### E8 — Pi coding-agent extension

- [Extension registration](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/src/extensions/codemode/index.ts).
- [Code Mode guide](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/docs/codemode.md).
- [CLI defaults](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/coding-agent/docs/cli.md).

### E9 — Standalone Pi sandbox

- [pi-codemode README](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/codemode/README.md): QuickJS/Wasm, injected capabilities, no persistence, cleanup/cancellation distinctions.

### E10 — pi-durable Code Mode

- [Implementation](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/durable/src/codemode/codemode.ts).
- [Park/restart test](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/packages/durable/test/codemode-park-restart.test.ts#L254): inspected assertion that unsafe effect is not rerun. Tests not executed here.

### E11 — Roam integration

- [Plugin](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/codemode.ts).
- [Permission/settings kind](https://github.com/earendil-works/pi/blob/d5c6ac060b2949b62a0ff274da7e27fb10ed0cbb/apps/roam/plugins/harness/codemode-kind.ts).

## Runtime sources and pins

### R1 — Wasmtime security and limits

Inspected **v52.0.1**, revision **`f2806c6e85233af950703a0b7df4a804458563ed`**:

- [Security model](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/docs/security.md).
- [ResourceLimiter](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/crates/wasmtime/src/runtime/limits.rs).
- [Configuration/fuel/epochs](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/crates/wasmtime/src/config.rs#L683-L775).
- [Async examples](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/docs/examples-async.md).

### R2 — Wasmtime compiled artifacts

- [Unsafe module deserialization contract](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/crates/wasmtime/src/runtime/module.rs#L374-L415).

### R3 — Wasmtime maintenance

- [Release policy](https://github.com/bytecodealliance/wasmtime/blob/f2806c6e85233af950703a0b7df4a804458563ed/docs/stability-release.md).
- [v51.0.2 patch release](https://github.com/bytecodealliance/wasmtime/releases/tag/v51.0.2).
- [LTS comparison pin v48.0.12](https://github.com/bytecodealliance/wasmtime/tree/41bebab129cd4beef397c702738ac0685c6b63d1).

### R4 — Wasmex

**v0.18.1**, revision **`610f49c375f378a4def452149039d81167997211`**:

- [Timeout documentation](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/lib/wasmex.ex#L399-L425).
- [Callback handling](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/lib/wasmex.ex#L555-L595).
- [Store executor](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/native/wasmex/src/store_executor.rs).
- [Runtime](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/native/wasmex/src/runtime.rs).
- [Instance callback wait](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/native/wasmex/src/instance.rs#L355-L380).
- [Environment/limits](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/native/wasmex/src/environment.rs#L100-L250).
- [Engine lockfile](https://github.com/tessi/wasmex/blob/610f49c375f378a4def452149039d81167997211/native/wasmex/Cargo.lock).

### R5 — Extism Elixir

Revision **`79d20e1b3778e0c7544902ee53a3e5dfe8a43b0f`**:

- [README](https://github.com/extism/elixir-sdk/blob/79d20e1b3778e0c7544902ee53a3e5dfe8a43b0f/README.md).
- [NIF implementation](https://github.com/extism/elixir-sdk/blob/79d20e1b3778e0c7544902ee53a3e5dfe8a43b0f/native/extism_nif/src/lib.rs).
- [Lockfile](https://github.com/extism/elixir-sdk/blob/79d20e1b3778e0c7544902ee53a3e5dfe8a43b0f/native/extism_nif/Cargo.lock).

### R6 — Extism runtime and OTP NIF boundary

- [Extism v1.42.0 source](https://github.com/extism/extism/tree/1a5bde176874640d111e4047baa8087438a1917e): manifests, timeouts, fuel/cancellation and host-function linking. Runtime is more current than Elixir SDK.
- [OTP NIF documentation](https://www.erlang.org/doc/apps/erts/erl_nif.html): scheduling, native failure and dirty-NIF cancellation constraints.

### R7 — WAMR

- [WAMR 2.4.6](https://github.com/bytecodealliance/wasm-micro-runtime/tree/0fa421193212b3fb45c7f59ec53662cc2851fcc7): public runtime API, classic/fast interpreter metering and blocking-operation termination hooks. AOT/JIT metering coverage was not established.

### R8 — JavaScript runtimes

- [QuickJS source pin](https://github.com/bellard/quickjs/tree/f0fd61a8dcbd85ab6cacd6fb48bef919c0bb6930) and [manual](https://bellard.org/quickjs/quickjs.html): memory/stack/interrupt APIs, modules and unsafe untrusted bytecode.
- [Javy v9.1.0 README](https://github.com/bytecodealliance/javy/blob/d9b6139ddaefe2be95cfd758c2a8e62fdd8de861/README.md).
- [Javy runtime](https://github.com/bytecodealliance/javy/blob/d9b6139ddaefe2be95cfd758c2a8e62fdd8de861/crates/javy/src/runtime.rs), [config](https://github.com/bytecodealliance/javy/blob/d9b6139ddaefe2be95cfd758c2a8e62fdd8de861/crates/javy/src/config.rs), [lockfile](https://github.com/bytecodealliance/javy/blob/d9b6139ddaefe2be95cfd758c2a8e62fdd8de861/Cargo.lock).
- [QuickJS-Emscripten source](https://github.com/justjake/quickjs-emscripten/tree/7b7af98e4e69757c64c27aac46a74e1e07229545): Asyncify suspension/reentrancy limits and JS-hosted integration.

### R9 — Lua and Luerl

- [Luerl v1.5.1 sandbox](https://github.com/rvirding/luerl/blob/772b25e9f6ac5cb84bfcde81cd187bad8408dab3/src/luerl_sandbox.erl).
- [Later inspected Luerl sandbox](https://github.com/rvirding/luerl/blob/7d09d1f73e1dd80a89e4e464b71f9e63e0397df8/src/luerl_sandbox.erl): reductions/time-limit ordering concern.
- [Lua source pin](https://github.com/lua/lua/tree/febad3d2559631411aaa9916597617ed5a76a185) and [manual](https://www.lua.org/manual/5.4/manual.html): allocator, hooks, coroutine/library boundaries.

### R10 — Python/WASM

- [CPython WASI README](https://github.com/python/cpython/blob/804bc649354ba0f329cfe0eaf5ce9fe8ac24fcd7/Platforms/WASI/README.md): tier/build support. Old `Tools/wasm` README paths no longer resolved.
- [Python WASM platform notes](https://docs.python.org/3/library/intro.html#webassembly-platforms): platform limitations.
- [Pyodide source pin](https://github.com/pyodide/pyodide/tree/73b596718bcdfd87fd56a08aef3c6e49d5cf8cb6) and [interrupt documentation](https://pyodide.org/en/stable/usage/keyboard-interrupts.html): JS-hosted runtime and interrupt-buffer semantics.

### R11 — Archived feasibility artifacts

- [VMware language runtimes](https://github.com/vmware-archive/webassembly-language-runtimes/tree/6e7674cf52edb8299bf34d4f7cb0a385c6ff728d): archived; not recommended as H's maintained production supply chain.

### R12 — Apple security/distribution

- [Allow JIT entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.allow-jit), with [machine-readable documentation](https://developer.apple.com/tutorials/data/documentation/bundleresources/entitlements/com.apple.security.cs.allow-jit.json).
- [Library-validation entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation), with [machine-readable documentation](https://developer.apple.com/tutorials/data/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation.json).
- [Code Signing Guide procedures](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/Procedures/Procedures.html).
- [H macOS permission design](../../docs/architecture/macos-permissions.md): stable helper paths are not proof of TCC attribution or sandbox confinement.

## Discovery/retrieval sources

### D1 — SQLite FTS5 (reference, not dependency proposal)

- [FTS5 documentation](https://www.sqlite.org/fts5.html): BM25, tokenizers, snippets, field weighting and index tradeoffs. Retrieved successfully. H's no-core-SQLite boundary remains unchanged.

### D2 — MiniSearch

- [README](https://github.com/lucaong/minisearch/blob/master/README.md) (mutable, checked 2026-12-29): small in-memory lexical search with prefix/fuzzy/field options. Design reference, not recommendation to add JS retrieval infrastructure to BEAM.

### D3 — Pagefind

- [Documentation](https://pagefind.app/docs/) (returned v1.6.0): static-site scoped lexical indexing/search. Useful contrast; H's live authorization/catalogue lifecycle differs.

### D4 — Rank fusion

- [Cormack, Clarke and Buettcher, RRF paper](https://cormack.uwaterloo.ca/cormacksigir09-rrf.pdf): PDF retrieved; **not text-extracted in this pass**. RRF is an optional future ranking reference, not a validated implementation recommendation here.

### D5 — ETS

- [OTP ETS documentation](https://www.erlang.org/doc/apps/stdlib/ets.html), returned OTP 29.2.1: table ownership/lifetime and access characteristics. Runtime index, not persistence.

### D6 — MCP structured results

- [MCP 2025-11-25 tools specification](https://modelcontextprotocol.io/specification/2025-11-25/server/tools): `structuredContent`, optional `outputSchema`, validation and untrusted annotation warnings. Useful contract input; MCP support in H is still proposed.

## Visualization references

### V1 — Airflow dynamic mapping

- [Mapped tasks](https://airflow.apache.org/docs/apache-airflow/stable/authoring-and-scheduling/dynamic-task-mapping.html), returned Airflow 3.4.1: runtime expansion, lazy results, map-size and concurrency limits, empty maps. Borrow interaction principles, not execution/retry semantics or a dependency.

### V2 — Airflow UI

- [UI overview](https://airflow.apache.org/docs/apache-airflow/stable/ui.html), returned Airflow 3.4.1: grid, graph, code, runs and task inspection. H must not copy unsafe generic clear/rerun actions.

## Access failures and evidence limits

- Stanford IR-book BM25 HTML/PDF requests failed with connection refused. Wikipedia BM25 returned 403. The discovery proposal uses standard BM25 math with explicit conventions and FTS5 as the successfully inspected implementation reference; it does not pretend those inaccessible pages were read.
- Old Airflow `core-concepts/dynamic-task-mapping.html` returned 404; the `authoring-and-scheduling/` path above succeeded.
- GitHub latest-release endpoints for QuickJS and CPython returned 404; source revisions were used rather than fabricating release numbers.
- `luerl/luerl` repository lookup returned 404; authoritative inspected repository is `rvirding/luerl`.
- Old CPython `Tools/wasm` README paths, guessed Javy plugin/build paths and guessed Wasmtime `docs/pulley.md` returned 404. Working source/tree locations are linked above; Pulley remains a candidate requiring a spike.
- Apple's notarization page returned a shell without substantive extracted documentation in this pass. The plan requires release verification; it does not claim notarization was tested.
- Provider documents and source snapshots are evidence of documented behavior, not confirmation of support through H's exact ReqLLM routes. No native provider protocol was exercised.
- No sandbox resource/cancellation, audit-quality, token-savings, indexing-latency or signed-release experiments were run. Those are follow-up gates, not results hidden elsewhere in this directory.
