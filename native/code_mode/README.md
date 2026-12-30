# External Code Mode runner

Implemented optional runner, **not an effect executor or a security certification**.
`hi-code-mode` is a standalone Rust executable embedding a source-built QuickJS
WebAssembly interpreter. Wasmtime executes the trusted interpreter; generated
JavaScript is data passed to that interpreter. There is no Node, native JS eval,
user-supplied WASM/bytecode, AOT deserialization, WASI context, or fallback runtime.
No Hex, persistence, or transport dependency is added to H.

## Build

Prerequisites: Rust/Cargo >= 1.98, Python 3, curl, tar (xz support), and shasum.
Release notice packaging additionally requires Python **3.11+** and the reviewed
Rust **1.100.0** commit (see [`notices/README.md`](notices/README.md)); other
compiler/runtime versions fail closed until their original notices are reviewed.
From the repository root:

```sh
export CODE_MODE_BUILD_DIR=$(mktemp -d /private/tmp/hi-code-mode-build.XXXXXX)
export CARGO_TARGET_DIR="$CODE_MODE_BUILD_DIR/target"
scripts/build-code-mode-runtime.sh
export HI_CODE_MODE_GUEST="$CODE_MODE_BUILD_DIR/quickjs-guest.wasm"
export HI_CODE_MODE_BIN="$CARGO_TARGET_DIR/release/hi-code-mode"

cargo fmt --check --manifest-path native/code_mode/Cargo.toml
cargo test --locked --manifest-path native/code_mode/Cargo.toml
cargo clippy --locked --all-targets --manifest-path native/code_mode/Cargo.toml -- -D warnings
python3 native/code_mode/tests/protocol.py
# Also exercise real 120/121-second deadline/watchdog paths:
CODE_MODE_SLOW_TESTS=1 python3 native/code_mode/tests/protocol.py
```

On Linux use a private `/tmp` directory instead. The script supports macOS
arm64/x86_64 and Linux arm64/x86_64. The 0.11.0 release verified **macOS arm64
and Linux arm64/x86_64** artifacts; macOS x86_64 is not a published target. See
[publication evidence](../../docs/announcements/v0.11.0/README.md).
There is no global installation. The script downloads bounded archives, verifies
SHA-256 before extraction/execution, source-builds the guest, and uses Cargo's
checked-in lockfile for the native executable. Subsequent builds re-verify and
re-extract archives. Choose a trusted private build directory, not a shared cache.
Do not put the build directory inside a source checkout with valuable files.

The single resulting executable needs neither the SDK nor `.wasm` alongside it.
`HI_CODE_MODE_GUEST` is a **trusted compile-time path**, not a runtime option. Direct
Cargo builds require that variable to point to the guest just produced by the
script. Do not supply an untrusted guest artifact. The build prints guest and
executable SHA-256 values. There is no network access at runner invocation time.

### Supply chain

- Wasmtime **52.0.1**, released 2026-12-22, exact Cargo pin, minimal features
  `std`, `runtime`, `cranelift`. The published release includes fixes for
  GHSA-2fwf-9c8x-wc25, GHSA-pjcp-54pf-p75p, GHSA-gcf4-4grr-pjg8.
  [Release](https://github.com/bytecodealliance/wasmtime/releases/tag/v52.0.1).
  This is a current ordinary release, **not LTS**: review supported versions and
  advisories before shipping and update promptly (ordinary support is short).
  GC, Winch, async host calls, component model, and compilation caches are not enabled.
- QuickJS **2026-06-04**, upstream source archive:
  `https://bellard.org/quickjs/quickjs-2026-06-04.tar.xz`, SHA-256
  `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`.
  This hash was recorded from the upstream HTTPS archive, not an independently
  signed provenance assertion. The script applies three asserted build changes:
  include WASI's `malloc.h`, disable OS Atomics, remove unused `setjmp.h`.
  It does **not** disable QuickJS stack checking or memory accounting.
- WASI SDK **35.0**, official release toolchain (Clang 23); architecture-specific
  SHA-256 pins in the build script match GitHub release asset digests.
  This is a verified prebuilt **compiler/toolchain**, not a precompiled runner or
  interpreter guest. QuickJS and our adapter are compiled locally. No unverified
  native artifact is executed.
- `Cargo.lock` contains registry source checksums and exact transitive versions.
  Cargo builds the native runner and Wasmtime locally; dependencies are optional
  to H because nothing invokes this build during core Mix builds.

Sources and flags are pinned; this is a reproducible build recipe, not a claim of
cross-host byte-identical signed binaries. QuickJS is MIT (full notice in
`QUICKJS-LICENSE`); Wasmtime is Apache-2.0 WITH LLVM-exception. WASI SDK/libc/compiler
builtins and Rust transitive dependencies carry their own notices. Bundle builds
now assemble reviewed original notices under `share/code-mode/notices/` using
`scripts/package-code-mode-notices.py`: full Cargo.lock superset (including
non-host crates), explicit missing-file family mappings, and pinned original
QuickJS/WASI/Rust runtime texts with URL/hash attribution. Changed dependencies,
toolchain or runtime recipe fail closed without reviewed coverage. See
[`notices/README.md`](notices/README.md) for the review, limits and update process.
This covers Code Mode, not all other bundled H components or advisory clearance.

## Live v2 ABI

One invocation starts with this UTF-8 NDJSON frame on stdin:

```json
{"version":2,"source":"return await tools.fs.read({path: input});","input":"README.md","capabilities":["fs.read"]}
```

The runner emits live host calls on stdout (IDs strictly increase from 1 to 256):

```json
{"call":1,"function":"fs.read","arguments":{"path":"README.md"}}
```

The host sends exactly one response for each outstanding call on stdin, unless
an error final terminates the invocation first:

```json
{"call":1,"ok":true,"value":{"text":"example"}}
```

Or rejects that promise with an `Error` carrying `code` and `message`:

```json
{"call":1,"ok":false,"error":{"code":"permission_denied","message":"Read denied"}}
```

The final stdout frame retains the existing v2 envelope (no cancel frame):

```json
{"ok":true,"value":{"text":"example"}}
```

```json
{"ok":false,"error":{"code":"javascript_error","message":"Code Mode javascript_error"}}
```

No descriptor plans, reducers, `results`, `h` alias, second request, or protocol v1
compatibility remain. All four request fields are required. Unknown/duplicate
request and reply fields, invalid UTF-8, trailing JSON, invalid reply shapes,
and replies to unknown/already-settled calls fail closed. JSON object key order
is unspecified. Capabilities are function IDs (not underlying tool names),
1–128 ASCII alphanumeric/`._-` bytes, at most 10,000 entries. The host must still
validate and authorize every call; the guest is not an authorization boundary.

**Keep stdin open until final output.** EOF is cancellation and immediately exits
without a guaranteed final response. A parent can dispatch callbacks serially:
the runner permits at most 32 outstanding wire calls, queues subsequent calls
inside the guest, and accepts replies in any order. Frames are at most 1 MiB
including LF. The native input queue is also bounded; unsolicited/flooded input
is not supported. The protocol is invocation-local, never resumable.

A valid error final may arrive while wire calls are still outstanding. It ends
the invocation immediately: the host must stop replying and cancel/clean up its
active callbacks. Success still requires all calls to drain. This is a semantic
update to v2, not a new envelope or version; hosts must accept an error final
with active calls rather than treating it as a protocol violation.

Ordinary final success/errors exit 0. Exit code alone is not success: require one
complete validated final frame. The main thread owns stdout and a **120-second
absolute deadline** covering input, compilation, guest CPU and awaited host work.
At the deadline it emits `timeout` and exits; no later calls are emitted. A hard
watchdog exits 124 at 121 seconds, including blocked output. A partially written
frame/native crash may prevent a final reply. Parent admission, outer-worker
cancellation and reaping should use the agreed **125-second** budget. Already
sent calls may have external effects: the parent owns cancellation/cleanup of
its callbacks. This runner cannot undo effects and never retries or replays.

## JavaScript and cooperative guest bridge

`source` is a strict-mode async function body with parameters `input`, `tools`,
and `api`. Calls return genuine promises resolved/rejected by host replies:

```js
const entries = await api({op: "search", query: "read"});
const file = await tools.fs.read({path: input.path});
if (file.value.content.includes("TODO")) {
  try {
    return await tools.call("editor.review", {text: file.value.content});
  } catch (error) {
    return {code: error.code, message: error.message};
  }
}
return {entries, reviewed: false};
```

- `tools.call(id, arguments)` accepts a declared capability and a strict JSON
  object, snapshots arguments immediately, and returns a promise. Invalid calls
  reject with `capability_denied`, `invalid_arguments`, or `call_limit`.
- `tools` has frozen, null-prototype namespace properties generated from the
  capabilities, including `tools.fs.read`, `tools.exec.bash`, extension IDs, etc.
  Namespace nodes can themselves be callable. For conflicting root `call` IDs
  or IDs unsuitable for property syntax, use `tools.call`.
- `api(query)` sends function **`$discover`**, with `query` as its arguments
  object using the normal discovery schema. `$discover` is a reserved bridge
  function, available without adding it to the capability list. Discovery does
  not grant new execution authority; other calls still require declared IDs.
- At most **256 accepted calls total**, **32 outstanding wire calls**. Further
  accepted calls queue inside the guest until replies release slots. Limits
  include discovery. Invalid calls are rejected before consuming a call ID.
- A successful root return **drains** pending host calls, promise continuations
  and queued calls before final output. Individual call rejections do not close
  the bridge. A **caught** `Promise.all` rejection still drains its siblings.
- An **uncaught root failure** closes the bridge as soon as the root failure is
  observed and produces a terminal error without dispatching queued calls or
  awaiting outstanding replies. Already sent calls may have external effects;
  the parent owns cancellation/cleanup, not rollback. There is no effect dispatch
  after final output.
- Detached unhandled rejections are not an early termination signal: tracking
  still allows later handlers and normal draining. Remaining unhandled rejections
  fail final output with the safe public rejection diagnostic.
  A promise with neither jobs nor host calls capable of settling it fails with
  `pending_promise`; CPU/job/deadline limits terminate nonsettling work.

The C adapter retains a QuickJS context, bootstrap bridge object and method
handles in private C values. The JS bridge retains its queue/resolvers and
captured intrinsics in lexical closures, not replaceable globals. Guest exports
`run`, `step`, `reply`, and bounded memory buffer accessors implement a cooperative
state machine: `step` drains microtasks and yields a call, wait status, or final;
`reply` settles a promise, then the next `step` continues that **same** interpreter.
Rust validates every outgoing call and incoming reply and retains outstanding
IDs independently. No Wasmtime async feature or new host/WASI import is needed.

Pure JS arrays/objects, strings, numbers, maps/sets internally, regex, typed
arrays, promises and eval inside the WASM interpreter remain available. No
Date, Atomics, std/os modules, process, require, filesystem/network/timer APIs,
console/print or WebAssembly. Dynamic imports have no module loader.
Math.random is deterministically seeded, not host entropy or secure randomness.

Return strict JSON: the serializer rejects undefined, nonfinite numbers,
BigInt, functions/symbols, cycles, sparse arrays, extra array properties, getters,
non-enumerable/symbol properties, custom-prototype objects and implicit `toJSON`.
Captured intrinsics resist global mutation. Proxy traps may execute during
inspection but remain guest-bounded; final serialization closes the call bridge
before inspection. Invalid Unicode surrogates cannot pass native JSON parsing.
Numbers use ordinary binary64 semantics; use strings for exact large integers.

### Public error diagnostics

Uncaught host errors retain their own string `code` and `message`. Ordinary
`Error("reason")`, syntax errors and thrown strings retain their message, with
`javascript_error` (or `syntax_error`) as the fallback code. Detached unhandled
rejections are tracked by promise identity, so later-handled errors cannot mask
another unhandled diagnostic. Tracking is bounded to 256 simultaneous unhandled
rejections; overflow fails with `guest_limit`.

Final error codes/messages are bounded to **80/8192 UTF-8 bytes**, without splitting
Unicode scalar values; lone surrogates become U+FFFD. Inspection uses only own
string-valued data descriptors or primitive thrown strings. It never reads
inherited diagnostics, getters, `stack`/`cause`, `toString` or `toJSON`. Proxy
reflection traps remain fuel-bounded, are caught on failure, and execute only
after the bridge closes, so error inspection cannot dispatch effects. Diagnostics
are explicitly public, not a secret-redaction mechanism: host callbacks must
supply public-safe messages without credentials or other sensitive material.

Namespace freezing iterates only explicitly created nodes and the generic call
function; it does not traverse or freeze generic function/object prototypes.
The 256-call budget is checked again after argument inspection, because proxy
traps may reenter the bridge and consume remaining slots during serialization.
Thus reentrant calls cannot grow the resolver table or queue past the total cap.

## Resource and authority boundaries

| Resource | Bound |
| --- | --- |
| Each input/output frame, including LF | 1 MiB |
| Decoded UTF-8 source | 32 KiB |
| JSON input parse | serde default nesting limit (128) |
| Output traversal | 64 depth, 100,000 nodes, bounded strings/intermediates |
| QuickJS accounted heap | 32 MiB |
| WASM linear memory | 64 MiB maximum, one memory |
| Instances / tables / table elements | 1 / 1 / 4,096 |
| WASM linear stack / QuickJS stack / Wasmtime native WASM stack | 1 MiB / 256 KiB / 512 KiB |
| Fuel across entire invocation, never reset by replies | 400,000,000 |
| Promise jobs across entire invocation | 10,000 |
| Outstanding host calls / total accepted calls | 32 / 256 |
| Wall budget / final hard watchdog / parent cleanup | 120 s / 121 s / 125 s |

There is no WASI implementation linked. Retained libc imports (`fd_close`,
`fd_seek`, `fd_write`, `poll_oneoff`) are allowlisted and **all trap**. Unknown
imports fail closed. The guest has no inherited stdin/stdout, other descriptors,
environment, arguments, mounts, clock, network or credentials. A constant local
`gettimeofday` seeds QuickJS without reading a host clock. Only the explicit
host bridge can request effects; H owns durable intent, approvals and dispatch.

Wasmtime bounds guest memory, not total process RSS/compiler allocations. Each
invocation compiles the trusted embedded module afresh; use a release executable.
The parent must enforce aggregate admission/RSS policy, minimal environment and
closed unrelated descriptors. No child subprocess is spawned by the runner.
This is not an OS sandbox or a durability/security certification: native runtime
vulnerabilities may acquire the helper user's authority. No hard RSS limit,
or OS confinement is implemented. Signed/notarized macOS and Linux release
verification is recorded separately in the
[0.11.0 publication record](../../docs/announcements/v0.11.0/README.md); it is not
sandbox certification or permission-continuity evidence. No continuation
persistence, recovery or automatic replay exists.

## Evidence

On macOS arm64, six Cargo tests, warning-free Clippy and formatting passed.
The black-box suite exercises real dynamic host-result branches, discovery,
catchable structured errors, out-of-order replies, the 32/256 limits, unawaited
calls/continuations, caught `Promise.all` rejection draining, uncaught root failure
with outstanding/queued calls and pending waits, closed-bridge diagnostic
extraction, hostile global mutation,
malformed replies, pure JS, strict serialization, absent ambient authority,
CPU/jobs/memory limits, EOF and no trailing frames. The opt-in slow cases exercise
actual 120-second blocked-host/incomplete-input deadlines and the 121-second
blocked-output watchdog. Tests use disposable subprocesses and fake callbacks,
not accounts, model calls, filesystem effects or a running H application. They
are regression evidence, not a sandbox escape audit.
