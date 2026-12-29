# External Code Mode runner

Implemented optional runner, **not an effect executor or a security certification**.
`hi-code-mode` is a standalone Rust executable embedding a source-built QuickJS
WebAssembly interpreter. Wasmtime executes the trusted interpreter; generated
JavaScript is data passed to that interpreter. There is no Node, native JS eval,
user-supplied WASM/bytecode, AOT deserialization, WASI context, or fallback runtime.
No Hex, persistence, or transport dependency is added to H.

## Build

Prerequisites: Rust/Cargo >= 1.98, Python 3, curl, tar (xz support), and shasum.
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
```

On Linux use a private `/tmp` directory instead. The script supports macOS
arm64/x86_64 and Linux arm64/x86_64; **only macOS arm64 has been exercised**.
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
builtins and Rust transitive dependencies carry their own notices. Distribution
must assemble their notices and perform its own supply-chain/license review.

## Locked v1 ABI

One UTF-8 JSON **line** on stdin, followed by one UTF-8 JSON line on stdout:

```json
{"version":1,"source":"return input.map(x => x * 2);","input":[2,3],"results":[],"capabilities":[]}
```

```json
{"ok":true,"value":[4,6]}
```

Failure shape (no stack trace, exception text, source, paths or credentials):

```json
{"ok":false,"error":{"code":"syntax_error","message":"Code Mode syntax_error"}}
```

All request fields are required; unknown top-level fields, duplicate top-level
fields, invalid UTF-8, trailing non-whitespace JSON and wrong types are rejected.
`version` must be 1. Object key order in responses is unspecified. `results` is
an array of JSON supplied by H, normally empty for preparation and populated for
a reducer. Capabilities are **catalogue function IDs**, e.g. `fs.read`, not
underlying tool names such as `read`. IDs are 1–128 ASCII alphanumeric/`._-`
bytes; at most 128 capabilities and 128 results are accepted.

**Keep stdin open while waiting for the reply.** EOF after the first frame means
cancellation. This matches an Elixir Port sending `JSON <> "\n"` and reading
`{:line, 1048576}`. `echo ... | hi-code-mode` is not a supported request lifecycle:
the pipe immediately closes input and can cancel the request. The Python tests
include the working subprocess pattern. Never send a second frame; any additional
byte cancels the invocation, and no second request is executed.

Ordinary success and structured errors exit 0. EOF cancellation exits 0 without
a guaranteed reply. The main thread emits a timeout error at 8 seconds, including
an incomplete input frame. An independent watchdog exits 124 at 9 seconds even
if compilation, guest execution, or writing to a blocked stdout does not finish.
A native crash, closed output pipe, or hard watchdog can prevent a complete JSON
reply. The parent must treat missing/truncated output or any unexpected exit as
failure, own admission/timeout/reaping, and never infer success from exit code alone.

Error codes: `invalid_request`, `input_limit`, `source_limit`, `runtime_error`,
`guest_limit`, `pending_promise`, `output_limit`, `invalid_result`, `timeout`,
`syntax_error`, `javascript_error`. Limits can overlap: a large allocation/output
may exhaust fuel or heap before reaching the final output-byte check.

## JavaScript and preparation / execution

`source` is a strict-mode **async function body**, with parameters `input`, `h`,
and `results`. It must return JSON-compatible data. Promise jobs are driven to
settlement; an unresolved promise with no pending jobs fails immediately. There
is no I/O event loop. Pure arrays/objects, strings, numbers, maps/sets internally,
regex, typed arrays, promises, functions/eval **inside the WASM interpreter** are
available. Return plain JSON, not typed arrays, maps, class instances, or functions.
`Date`, Atomics, std/os modules, process, require, filesystem/network/timer APIs,
console/print, and WebAssembly are absent. Dynamic imports have no module loader.
Math.random is deterministically seeded with a constant; it is not host entropy
and must never be used for security or identifiers requiring uniqueness.

```js
return h.plan([
  h.fs.read({path: "README.md"}, "readme"),
  h.call("history.search", {query: input.query}, "matches")
], {on_error: "stop", reduce: "return results;"});
```

- `h.call(function_id, arguments, label?)` returns the plain descriptor
  `{function: function_id, arguments: arguments, label?: string}`. It checks the
  ID against the request capabilities and validates arguments as strict JSON.
- `h.fs.read/write/edit`, `h.exec.bash`, `h.history.search`, `h.agents.wait`, and
  `h.signals.wait` accept `(arguments, label?)` and call the corresponding ID.
- `h.plan(operations, options?)` returns
  `{type:"h.code.plan",version:1,operations,on_error:options.on_error||"stop"}`,
  plus `reduce` when supplied. At most 128 operations. The reducer is source text,
  not a captured function or continuation.
- **No helper runs an effect, records an implicit operation, discovers a catalogue,
  or waits for a host result.** `await h.fs.read(...)` just returns the descriptor.
  Return a plan explicitly. Discover catalogue entries directly through H first.
- H validates the complete plan, function schemas, labels, reducer source,
  `on_error`, capabilities, approvals, ownership, replay policy and limits before
  executing anything. Guest checks are convenience only: source can construct or
  mutate descriptors directly. Returned JSON is never an authorization token.
- Preparation evaluates once and returns data/a plan. H's coordinator owns durable
  intent and executes approved operations outside this process. A separate fresh
  invocation can run a pure reducer over the bounded `results`. This runner has
  no host executor, persistence, sessions, resumable continuations or replay logic.

The serializer rejects undefined (including nested properties), nonfinite numbers,
BigInt, functions/symbols, cycles, sparse arrays, extra array properties, getters,
non-enumerable or symbol properties, custom-prototype objects and implicit
`toJSON` conversions. It captures intrinsics before untrusted source runs, and
never invokes getters or `toJSON` to make values serializable. Proxy traps may
execute during inspection but remain inside guest limits. Ordinary ECMAScript
number semantics apply (binary64 precision and JSON's normalization of negative
zero); use strings for exact large integers. Invalid Unicode surrogate strings
cannot pass the native JSON response parser.

## Resource and authority boundaries

| Resource | Bound |
| --- | --- |
| Entire input/output line, including LF | 1 MiB each |
| Decoded UTF-8 source | 32 KiB |
| JSON input parse | serde default nesting limit (128) |
| Output traversal | 64 depth, 100,000 nodes, bounded strings/intermediates |
| QuickJS accounted heap | 32 MiB |
| WASM linear memory | 64 MiB maximum, one memory |
| Instances / tables / table elements | 1 / 1 / 4,096 |
| WASM linear stack / QuickJS stack / Wasmtime native WASM stack | 1 MiB / 256 KiB / 512 KiB |
| Fuel (includes guest initialization, JS parsing/jobs/serialization) | 400,000,000 |
| Promise jobs | 10,000 |
| Wall budget / final hard watchdog | 8 s / 9 s from process startup logic |

There is no WASI implementation linked. The embedded module's four retained
libc imports (`fd_close`, `fd_seek`, `fd_write`, `poll_oneoff`) are explicitly
allowlisted and **all trap**. Unknown imports fail closed. No guest-visible
host functions expose inherited stdin/stdout, other descriptors, environment,
arguments, mounts, clock, network or credentials. A constant guest-local
`gettimeofday` implementation seeds QuickJS without reading a host clock.

Wasmtime bounds guest memory, not total process RSS or compiler allocations.
Every invocation compiles the trusted embedded module afresh; startup is roughly
0.6–1.0 seconds on the tested macOS arm64 host. Debug builds can exceed the runner
wall budget: **use the release executable**, not `cargo run` without `--release`.
The parent needs aggregate concurrency/RSS policy and should launch with a minimal
environment and closed unrelated file descriptors. No child subprocess is spawned
by the runner. EOF immediately terminates all its threads, with no external effect
to replay or cancel.

This is not an OS sandbox: a native Wasmtime/compiler vulnerability could acquire
the helper user's authority. No hard RSS limit, OS confinement, macOS code signing,
notarization, x86_64/Linux shipping verification or hardened-runtime entitlement
verification is claimed. Runtime updates, launch isolation and distribution gates
remain operator/integrator responsibilities. No durability claim is made.

## Evidence

`cargo test` covers framing, validation, an actual embedded-guest transform,
fuel exhaustion and invalid output. The Python black-box suite exercises async
transforms/reducers, every helper, no actual effects, syntax/rejection, unresolved
promises, infinite loops/jobs/recursion, allocation, missing ambient APIs, dynamic
imports, strict output/prototype mutation, Unicode/byte output bounds, oversized
and malformed input, stdin disconnect, the incomplete-frame watchdog, and a
blocked-stdout hard-watchdog exit. The macOS arm64 run passed 3 Cargo tests and
12 black-box test groups, plus warning-free Clippy and formatting checks.
Tests start only disposable owned subprocesses with a minimal fake environment;
no provider/model calls, accounts, host executor or full H app are involved.
These are regression tests, not a sandbox escape audit.
