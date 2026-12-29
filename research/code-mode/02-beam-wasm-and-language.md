# Untrusted code on BEAM + WebAssembly

**Status: source research and proposed spikes, not a security certification or implemented sandbox.** Checked 2026-12-29. No runtime was built or executed. Pins, licenses and primary references are in [sources](sources.md); recheck advisories and packaged artifact versions before selecting a dependency.

## Recommendation

Spike a **small external Wasmtime runner with a trusted QuickJS-in-Wasm interpreter**, accepting bounded untrusted JavaScript source and JSON. Start with pure computation, then one brokered read-only capability. Compare Wasmex for integration cost/performance. Keep Luerl as a narrower pure-BEAM alternative if Lua is acceptable. Defer Python and a general arbitrary-Wasm plugin interface.

This means BEAM owns coordination/persistence while a supervised external helper owns the native runtime. It is not "execute arbitrary Elixir safely inside BEAM". If an in-VM requirement is strict, Wasmex is the best inspected candidate, but it accepts shared-VM native failure risk and needs cancellation/patching evidence.

No dependency is approved or added by this research. The dependency-free requirement is realistic for **catalogue retrieval**; a production WASM runtime necessarily adds a compiler/native/runtime supply chain. Keep that cost explicit, perhaps as an optional separately built runner rather than a core Hex dependency.

## Threat model and non-guarantees

Treat generated source, inputs, retrieved text, tool outputs, filenames and output strings as untrusted. Protect H's credentials, durable store, daemon availability, unrelated filesystem/network resources and other sessions.

- **BEAM is not an authority sandbox.** Arbitrary Elixir/Erlang evaluation can invoke OS/file/network/runtime APIs. Process isolation and supervision do not remove that authority. Never `Code.eval_string` generated code.
- **WASM is not a policy for host functions.** Guest memory isolation does not constrain a host import that runs `bash` or reads arbitrary paths. `h.exec.bash` explicitly delegates to H's execution environment; it is outside the pure sandbox guarantee.
- **NIFs share the daemon process.** A native crash or memory corruption can bring down the VM. Dirty scheduling avoids certain scheduler stalls; it is not native containment or cancellation.
- **An external helper is crash containment, not automatically an OS sandbox.** A compromised native runtime running as the same user may retain that user's authority unless separately confined.
- **`cwd` and workspace leases are not confinement.** Exact-directory leases coordinate callers; they do not restrict actual paths touched.
- **Supervision is not persistence.** Restarting a runner never authorizes re-running its source or external effects.

Initial scope should be a fixed, pinned interpreter and allowlisted imports, **not model-uploaded native/AOT modules**. No ambient home/workspace mount, environment secrets, inherited extra file descriptors, network, shell, package installation or generic BEAM callback.

## Candidate matrix

| Candidate | Strengths | Risks/gaps | H decision |
|---|---|---|---|
| External Wasmtime | Fuel, epochs, store limits, async imports, mature security model; killable helper boundary | IPC/packaging required; host calls/RSS need separate bounds; OS confinement separate | Preferred initial spike. |
| Wasmex | Direct Elixir integration; current timeout interrupts guest execution; async native executor and store/fuel limits | NIF shares VM; callback cancellation gap to test; wrapper/engine patch lag | Best comparator; not assumed safe solely because it is idiomatic Elixir. |
| Extism Elixir SDK | Simple plugin interface, manifests/cancel handle | Inspected SDK lacks custom host functions; ordinary NIF scheduling; old engine lockfile | Reject as-is for capability-rich Code Mode. |
| Extism external Rust helper | PDK ecosystem, manifests, memory/timeout/HTTP bounds | Extra abstraction and synchronous host-call concerns; still needs H broker | Only if plugin compatibility pays for it. |
| WAMR external helper | Small configurable interpreter/AOT/JIT; interpreter-only avoids JIT; instruction metering exists | More C embedding; behavior depends heavily on build/mode; async host work less turnkey | Secondary footprint/no-JIT comparison. |
| Luerl | Lua in Erlang, no new native engine; BEAM scheduling | Shared VM resources, capability audit, wall-time caveat in sandbox helper | Good for narrower pure-data scripting, not equivalent isolation. |
| Native Lua/QuickJS NIF | Small embeddable interpreters | Native engine compromise/crash affects H | Not the preferred boundary. |

## Wasmtime: controls and their limits

Sources: [R1–R3](sources.md).

Wasmtime's model protects guest control flow, call stacks and linear-memory accesses; WASI can supply capability-based access. Correctness still depends on runtime/compiler/host implementation and configuration.

Use complementary controls:

- **Fuel:** budget instrumented guest computation, including the interpreter executing JS. Not a JS statement count; calibrate per runtime build.
- **Epoch interruption:** owner-driven interruption/yield checks, useful for wall deadlines. Not a hard real-time guarantee.
- **Store resource limits:** bound memory size **and number of memories**, table growth/count, instances and stacks.
- **Async host functions:** suspend guest execution while an H request is outstanding without blocking a native thread indefinitely.
- **External process watchdog:** bound compiler/runtime failure and reap owned processes when cooperative cancellation fails.

Fuel/epochs do not stop arbitrary blocking host code. `ResourceLimiter` does not cover all runtime/host allocation; it is not an RSS cap. Compilation, caches, IPC queues, copied results, logging and host allocations need separate limits/admission. Some bulk operations check interruption at boundaries.

A bridge can be synchronous from the guest language's perspective but asynchronous in Wasmtime: send one bounded host request, suspend guest, await a reply, then resume. This is **ephemeral suspension**, not durable continuation. An initial one-outstanding-call protocol is easier to audit than reentrant async callbacks. JS `await` syntax can be supported only if the chosen interpreter wrapper correctly drives its job queue; the exact API is a spike decision.

Never hold a native mutex or BEAM coordinator callback open across a host round trip. A dead host request must have its own timeout, cancellation and queue ownership.

### Compiled artifacts are executable code

Wasmtime `Module::deserialize` is unsafe for arbitrary bytes: compiled artifacts contain native code and are not validated like untrusted Wasm. Do not accept model/user `.cwasm`, arbitrary QuickJS bytecode or guest-writable compilation caches. Accept source through a trusted pinned compiler/interpreter. If compiled caching is later used, bind it to input digest, compiler/runtime version, target and configuration, and keep it outside guest-writable paths.

The compiler/preinitializer also processes untrusted input and may run guest initialization. Bound and isolate it too; only bounding final execution is insufficient.

## Wasmex: viable, but inspect the actual version

Sources: [R4](sources.md). Inspected **v0.18.1**, revision `610f49c375f378a4def452149039d81167997211`.

The current source is more capable than older descriptions:

- A Tokio executor owns each Store.
- Per-store command queue capacity is 1,024; H should impose a much smaller admitted workload, not fill a library queue.
- An epoch ticker operates on a nominal 10 ms interval.
- Native deadlines request execution interruption.
- Fuel and store limits are available; macOS arm64/x86_64 prebuilt NIF targets are present.

**Do not claim its timeout only stops a `GenServer.call` wait** at this pin: it explicitly interrupts CPU-bound Wasm. However, imported core callbacks run in the Wasmex GenServer's `handle_info`; native code awaits the Elixir response. The inspected callback wait loop does not itself select on the interrupt flag while the deadline path waits for the running future. A stuck callback may therefore defeat timely teardown. This is a source-derived concern to test, not a measured exploit/failure claim.

Defaults need tightening: fuel off; linear memory limit 256 MiB **per memory**; large memory/table/instance count defaults; WASI P2 can inherit standard streams (HTTP defaults off). Do not inherit WASI defaults into H unchanged.

The inspected lockfile has Wasmtime 51.0.0; later 51.0.2 includes security fixes. Verify actual prebuilt artifact contents and provenance rather than assuming a semver range implies patched binaries. Applicability of advisories depends on enabled features; this was not a full vulnerability audit.

Choose in-VM Wasmex only if measured latency/packaging benefits justify native blast radius, host-callback cleanup is bounded, daemon responsiveness is proven, and engine security updates can ship promptly.

## Extism: runtime versus SDK

Sources: [R5–R6](sources.md).

The runtime offers useful plugin facilities: manifests with allowed hosts/paths, timeouts, memory pages, HTTP-response/variable bounds, cancellation and fuel options. Those are not automatically the same features exposed by every SDK, and allowed hostnames alone are not a complete redirect/DNS/SSRF policy.

At inspected Elixir SDK revision `79d20e1b3778e0c7544902ee53a3e5dfe8a43b0f`:

- README says custom host functions are unsupported.
- `plugin_new_with_manifest` / `plugin_call` use ordinary Rustler NIF annotations, without dirty scheduling.
- Checked-in lockfile pins Extism 1.0.0 / Wasmtime 16.0.0.
- Observed last commit is October 2024 and release January 2024.

Long execution or compilation in an ordinary NIF is incompatible with H's responsiveness requirements. OTP also warns that killing a process in a dirty NIF does not stop the native work. Reject this SDK as-is. The more current Extism runtime can be assessed in an external helper if its PDK abstraction has a concrete benefit; H still owns authorization, effects and recovery.

## Language decision

### JavaScript first, TypeScript signatures for documentation

**Recommended default:** a documented ECMAScript subset/runtime profile, plain JS source, JSON input/output and a small `h` host facade. Familiar syntax, arrays/objects and broad model code exposure make it a practical hypothesis, not a measured proof of superior model accuracy. Do not require TS compilation merely for short snippets; generated TS-style declarations can document JS-callable contracts.

QuickJS inside WASM keeps the parser/interpreter/JS heap within guest memory. Disable its `std`/`os` modules, dynamic/native module loading, ambient timers and network. QuickJS has memory/stack/interrupt controls, but the outer WASM limits still matter. QuickJS bytecode is version-dependent and not security-checked for untrusted input.

**Javy** is a useful reference/baseline. At v9.1.0 it uses QuickJS/rquickjs and produces standalone or dynamically linked Wasm. Its README reports standalone modules around 869 KB minimum versus 1–16 KB dynamic modules plus the shared runtime. These are upstream figures, not H measurements. It is not Node; promise support alone does not supply an I/O event loop. Its runtime assumes short-lived instances in some cleanup paths: fresh instances are the safe first policy. Its compiler lockfile includes older Wasmtime versions, so toolchain patching needs review too.

**QuickJS-Emscripten** is primarily JS-hosted (browser/Node/Deno/Bun). Its Asyncify variant can suspend synchronous guest execution, but permits one suspension at a time per module; nested reentrancy can fail, and size/performance costs apply. Useful prior art, not necessarily the shortest path to BEAM. Wasmtime async imports can avoid introducing a second JavaScript host just for suspension.

### Lua / Luerl

Lua's small surface and coroutines are attractive. Lua-in-Wasm offers an outer sandbox analogous to QuickJS-in-Wasm; disable `io`, `os`, `package`, debug/native loading and untrusted binary chunks. Native hooks do not interrupt arbitrary C host calls.

Luerl avoids a new native engine and runs Lua in Erlang. Its sandbox helper supplies reductions/time controls and removes selected functions, but a minimal allowlist is preferable. At v1.5.1 and inspected later source, enabling `max_reductions` waits in `wait_reductions` before entering the timeout receive: the timeout is not an independently enforced simultaneous wall deadline. Use an owner-side deadline and bound blocked callbacks. Process heap limits do not cover total VM/native memory.

If model performance and desired library surface permit Lua, Luerl is worth a pure-computation comparison. It does not satisfy the same containment goal as an external WASM runner. Do not expose a generic Erlang-call bridge.

### Python

CPython-WASI is feasible; the inspected upstream documentation lists tier-2 WASI support and Wasmtime-based build/test tooling. It is plausible for bounded JSON work and curated pure-Python libraries. It is not host Python: process creation, signals, sockets, threads and native-extension availability differ. Runtime/library footprint, startup, memory and fuel costs need measurement.

Pyodide is a richer Emscripten/JavaScript-hosted distribution, not a generic WASI module to drop into Wasmex. Its scientific packages are useful when specifically needed, but introduce a larger JS/package environment. Its documented interrupt buffer raises `KeyboardInterrupt`, which guest code can handle; it is not an uncatchable host execution budget.

The VMware WebAssembly language-runtime repository is archived. Treat its binaries as feasibility evidence, not an owned production update chain. **Defer Python** until a concrete package/workload requirement outweighs the footprint and embedding complexity. Anthropic PTC's use of Python does not require H's local Code Mode to use it.

## WAMR and no-JIT alternatives

Source: [R7](sources.md). Inspected WAMR 2.4.6.

WAMR provides interpreter/AOT/JIT configurations, allocator/stack/heap controls, memory-page limits, termination and an instruction-count limit API. Instruction metering exists behind `WAMR_BUILD_INSTRUCTION_METERING` and was confirmed in classic/fast interpreters. Coverage in every AOT/JIT mode was **not established**; do not assume configuration-independent guarantees or claim WAMR lacks budgeting entirely.

Blocking-call termination depends on platform wakeup hooks. Keep bounds checks enabled. An interpreter-only external build is a credible size/no-JIT comparator. Wasmtime Pulley is another interpreter candidate, but its selected-build behavior remains a spike question. Avoid adding two production runtimes before one demonstrates a concrete shortcoming.

## H bridge and resource policy

```text
session coordinator: durable intent / policy / tasks / settlement
    ↕ bounded, validated requests and replies
runtime owner: admission / watchdog / fencing / cleanup
    ↕ framed IPC, no owner API credential
external runner → Wasmtime Store → pinned JS runtime.wasm → generated source
```

Only plain validated data crosses into the guest. Host-owned capabilities resolve operations; source cannot choose arbitrary modules, filesystem mounts or session scopes. Host return data is untrusted to the interpreter and bounded independently of guest memory. IPC must reject malformed, oversized, duplicate, stale and out-of-order frames as appropriate.

| Resource | Required bound |
|---|---|
| Source/input | Bytes, nesting, parser work and compile deadline. |
| Guest work | Fuel plus wall timeout/epochs; startup/init included. |
| Guest state | Memory size/count, tables, instances, stack and JS job queue. |
| Native/host state | Runner RSS/accounting, compiler concurrency, cache size, host buffers. |
| Host operations | Total calls, outstanding calls, argument/result size, per-call timeout. |
| Output/artifacts | Total bytes/rate, complete-record truncation, retention/quota. |
| Global load | Runner slots, per-session quota, aggregate memory and fairness. |
| IPC | Frame/queue limits, backpressure, no unbounded mailbox forwarding. |

Suggested initial experiments might use a small source cap, tens-of-MiB input/output-independent guest budget and seconds-scale compute timeout, but choose shipping values from measurement. JS fuel consumption is interpreter-version-dependent. A universal magic limit would be misleading.

Cancellation order: commit/revoke admission → interrupt guest → cancel broker work where possible → grace deadline → terminate/reap owned runner → reject late messages → record uncertain effects honestly. Reporting timeout must not free a concurrency slot while the native work is still alive. Killing the helper cannot undo a sent HTTP request or applied file mutation.

Long approvals/signals belong to H's durable state, not resident runners. See [the two execution tiers](03-tools-and-execution.md). Do not silently resume by rerunning arbitrary source.

## macOS distribution

Sources: [R12](sources.md) and [H macOS boundaries](../../docs/architecture/macos-permissions.md).

An external helper permits a stable app-relative executable/signing identity and runner-specific permissions; a NIF applies executable-memory requirements inside the BEAM host and enlarges its native trusted computing base.

Verify the **exact shipping build** on arm64/x86_64 as supported:

- Hardened runtime and executable-memory/JIT behavior (`allow-jit` / `MAP_JIT` where applicable).
- Nested code signing, notarization and quarantined installation.
- NIF library validation (same Team ID where required); do not disable it merely to avoid proper signing.
- CLI, bundled app and service launch paths, upgrades and child cleanup.
- Environment/fd inheritance and no unintended credential/home/workspace access.
- Real TCC attribution; helper filename is not proof of permission ownership.

AOT does not automatically remove executable-memory requirements. Interpreter-only variants are useful comparisons. Full Disk Access is not an authorization grant to generated scripts. If containment against a native runtime escape is required, evaluate a real OS-sandboxed helper or an isolated remote/container/VM execution environment; do not call a same-user subprocess OS-sandboxed.

## Supply chain and lifecycle

Record runtime/compiler/interpreter/WASI versions, license notices, build configuration, artifact checksums/provenance and enabled features. Choose a patched supported release, not just the newest wrapper package. Wasmtime's inspected policy has 24-month LTS support versus two-month ordinary release support; a supported LTS may suit H better than monthly major upgrades.

Licenses at inspected pins: Wasmtime/WAMR/Javy Apache-2.0 with LLVM exception; Wasmex/QuickJS-Emscripten MIT; QuickJS/Lua MIT-style; Extism BSD-3-Clause; Luerl Apache-2.0; CPython PSF plus incorporated licenses; Pyodide MPL-2.0 plus package-specific licenses. This is an inventory lead, not a legal review or transitive notice audit.

Owner and patch cadence are part of the decision. A wrapper with current releases may still bundle an outdated engine. No candidate here is certified by merely reading its README.

## Required spike evidence

1. Pure JSON-in/out: cold/warm startup, parse/compile, RSS, CPU, throughput, daemon responsiveness and cleanup.
2. Adversarial limits: infinite loop, recursion, memory/table growth, huge source, init/start-function loop, output flood, pending-job loop and malformed IPC.
3. One async read-only host call: never-reply, callback crash, cancellation, stale reply, oversized result, queue saturation and parent disconnect.
4. Fake effect broker: crash before intent, after intent, after effect/before outcome, and after outcome/before guest delivery; no unsafe replay.
5. Approval/workspace/signal waits: no hidden resident evaluator in a claimed zero-worker state.
6. Signed release: architectures, entitlements, quarantine, app/service paths, update and reaping.
7. Capability escapes: no ambient filesystem/network/BEAM/import access; host `bash` explicitly classified as privileged delegated execution.

Do not claim durability until storage, VM restart and ambiguous-effect tests pass. Do not claim hard RSS/cancellation guarantees until measured on the chosen host/runtime configuration. The [implementation plan](07-implementation-plan.md) makes these gates explicit.
