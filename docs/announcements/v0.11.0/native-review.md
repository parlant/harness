# 0.11.0 Code Mode native review

> **Historical review, not a current advisory scan.** This December 29 disposition
> predates signed-artifact verification and publication; those later results and
> their GUI/TCC limits are in the [publication record](README.md). References below
> to outstanding platform or notice gates describe the review's original scope.

Review performed 2026-12-29 UTC (local worktree dated 2026-12-30), macOS arm64,
Rust/Cargo 1.100.0. Scope: optional native Code Mode runner, not the published
Hex source/runtime. No `.ex` changes, new dependencies, global installation,
signing, credentials, publication or push in this review.

## Disposition

- **Native Rust advisory blocker resolved by patch and re-gate:** exact
  `serde_json` pin 1.0.149 → **1.0.157**, the latest non-yanked compatible version
  returned by crates.io at review time (MSRV 1.71 < runner's 1.98 minimum).
  Only its version/checksum changed in `Cargo.lock`; no graph additions.
- **Default-four resource admission accepted as an operational limit**, with
  measurements and qualifications below. This is not a hard aggregate RSS cap.
  No Elixir/runtime policy change is required for this disposition.
- **Pinned QuickJS/SDK accepted with the explicit residual risk below**, not
  declared advisory-clean or independently audited. Full toolchain security
  certification is not a release requirement established by this review.
- These dispositions close the advisory/resource *review* blockers for this
  native source revision. They do not approve a signed H.app, replace the
  parent's notice/license packaging review, or waive platform distribution gates.

## Dependency/advisory evidence

A real public `POST https://api.osv.dev/v1/querybatch` used **every registry entry**
in the final native lockfile, including target-specific/optional entries, with
`{"package":{"ecosystem":"crates.io","name":"…"},"version":"…"}`.
On 2026-12-29 at approximately 23:17 UTC: **109 queries, 109 responses, zero
version matches**. Lock SHA-256:
`936c51b3a888903fa978755b3b9625bc1999065b375eefd74f69a169abd4da5c`.
This is an OSV snapshot, not a cargo-audit run, proof of reachability, SBOM/linkage
proof, or guarantee that no vulnerabilities exist.

The prior 1.0.149 query matched RUSTSEC-2026-0649 / -0650 (fixed 1.0.157) and
-0659 (fixed 1.0.156). Patching avoids relying on the prior applicability
argument: enabled serde_json features are only `default`/`std`, not `raw_value`;
this helper parses `Value` and string keys, not bool-key maps. The final query
no longer matches those records. Wasmtime remains exactly **52.0.1**; its
[official release](https://github.com/bytecodealliance/wasmtime/releases/tag/v52.0.1)
confirms fixes for GHSA-2fwf-9c8x-wc25, GHSA-pjcp-54pf-p75p and
GHSA-gcf4-4grr-pjg8. Minimal runtime/Cranelift features remain unchanged.

Other clients were checked, not silently assumed fixed: in this worktree both
`clients/import/Cargo.lock` and `clients/tui/Cargo.lock` **already resolve
serde_json 1.0.157**, despite the TUI manifest's compatible `"1.0.149"` lower
bound. Whole-lock OSV queries returned **28/28** and **113/113** responses,
respectively, with **zero matches**. Both feature trees show only default/std;
source search found no RawValue or bool-key map deserialization. Their locks and
sources were not modified. Older artifacts/branches retaining 1.0.149 are not
cleared by this review; their exact locks/features need separate disposition.

### QuickJS release mapping, including unresolved records

The [official download page](https://bellard.org/quickjs/) still lists
**2026-06-04** as its latest release. Its [Changelog](https://bellard.org/quickjs/Changelog)
says “misc bug fixes”, not an exhaustive security attestation. The build verifies
archive SHA-256
`b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`.
All 15 compiled upstream source/header files in that unmodified archive were
byte-compared against official repository release commit
[`3d5e064e9dd67c70f7962836505a7fa067bf0a4e`](https://github.com/bellard/quickjs/commit/3d5e064e9dd67c70f7962836505a7fa067bf0a4e)
(2026-06-04, “new release”): all matched. The documented three local build
adaptations are applied only after archive verification/extraction.

An OSV OSS-Fuzz package query returned **31 records**. Git ancestry against that
release establishes **25 records' fixed commits are included**. This includes
OSV-2026-703 (fix `e182e3df5c51017a7faa97a654b3f2b9c6330448`) and OSV-2026-764
(fix `d73189dd5a582c19c565774bd56fed4e72d33c99`). Two historical records,
OSV-2020-1053 and -1171, name `horhof/quickjs`, not the official repository;
no cross-fork fix mapping is asserted for those two.

**Four records remain open-ended and include the release's ancestry:**

| OSV record | Reported failure |
| --- | --- |
| OSV-2024-204 | Heap-use-after-free in JS_NewObjectFromShape |
| OSV-2024-207 | Heap-buffer-overflow in emit_goto |
| OSV-2025-1018 | Stack-buffer-overflow in lre_exec |
| OSV-2025-1039 | UNKNOWN WRITE in fuzz_regexp |

A separate real `POST https://api.osv.dev/v1/query` with
`{"commit":"3d5e064e9dd67c70f7962836505a7fa067bf0a4e"}` returned exactly those four.
They are **not dismissed as fixed or unreachable**; regexp and JS compilation
are available. The review accepts residual guest-interpreter memory-corruption
risk because QuickJS executes **inside Wasmtime**, not as native host code:
64 MiB capped linear memory, fuel/stack/deadline limits, no WASI implementation,
no user bytecode/modules or AOT deserialization, and only trapping allowlisted
libc imports. Host authorization remains outside the guest; escaping QuickJS
alone does not grant filesystem/network authority. A Wasmtime/native-runtime
vulnerability could still compromise the helper user. Monitor upstream/OSV and
rebuild/re-gate when a suitable official release or security fix is selected;
this is not an OS sandbox, escape audit, or claim that QuickJS is clean.

### Pinned SDK/toolchain review

[WASI SDK 35.0](https://github.com/WebAssembly/wasi-sdk/releases/tag/wasi-sdk-35)
was published 2026-12-11. The release API asset digests match **all four**
architecture-specific archive SHA-256 pins in the build script. The arm64 macOS
archive was reverified and freshly extracted here. Its `clang --version` reports
**23.1.6-wasi-sdk**, LLVM commit `5b10d2d74929eae78912771222c9855af97496f4`,
matching the SDK release's llvm-project gitlink; wasi-libc is pinned there to
`1b72a152edb329d7b8400d03d5db85ede3dd13ac`. Release notes explicitly describe
updates to LLVM 23.1.6 and wasi-libc.

Public GitHub security-advisories API queries for `WebAssembly/wasi-sdk` and
`bellard/quickjs` both returned empty arrays. That is limited repository evidence,
**not** an LLVM/libc-wide advisory clearance, and does not override OSV above.
The SDK compiler consumes trusted pinned C sources locally; compiler binaries
are not shipped with the standalone runner. Linked libc/compiler builtins still
require the parent's notice review. Accept the verified pinned official SDK for
this build; no unbounded “certify the entire toolchain” blocker is introduced.

## Resources and accepted operational limit

Read `H.CodeMode.Admission`, `Runtime`, native Rust/C/JS and protocol tests.
Production daemon starts one admission server with no override: **4 slots**.
The module accepts explicit limits 1..16, but that is not evidence that 16 is
suitable for production. Excess acquisition returns busy rather than starting a
runner. Slots release on confirmed exit; owner loss/unconfirmed cleanup retains
a slot for **125 seconds**, rather than assuming worker death proves exit.
Admission is per server/daemon, not machine-wide across independent daemons.

Per invocation: 1 MiB wire frames, 32 KiB source, serde nesting limit 128,
10,000 capability entries of at most 128 bytes, 32 outstanding wire calls,
256 total calls, two native sync channels of capacity 32, guest serialization
64 levels/100,000 nodes, 32 MiB QuickJS accounted heap, 64 MiB WASM memory,
400 million fuel, 10,000 jobs, and 120/121-second deadline/watchdog. The host
also enforces 32 concurrent callbacks and bounded frames/errors; public result
projection is 32 KiB. These constrain retained protocol work, **not all BEAM or
native allocations**: encoding precedes admission, callback implementations may
allocate or perform effects, and the admission mailbox is not a memory limiter.

Fresh patched release runner, empty environment/closed unrelated descriptors,
disposable subprocesses, fake `hold` callback: allocate/fill a 20 MiB Uint8Array,
retain for five seconds, validate returned length/last byte and exit 0. Includes
startup/compilation; RSS sampled via `ps` roughly every 20 ms plus sampling cost:

| Concurrent runners | Sampled peak aggregate RSS | Individual wait4 peak RSS bytes |
| --- | --- | --- |
| 1 | 75,168 KiB / **73.41 MiB** | 76,972,032 |
| 4 (production default) | 341,792 KiB / **333.78 MiB** | 91,652,096; 82,313,216; 88,211,456; 87,834,624 |

Prior unpatched observations were 84.94 MiB single / 381.70 MiB aggregate-four;
variation is expected, not a promised patch improvement. RSS sums can double
count shared pages; sampling can miss peaks. Neither test measures adversarial
worst case, parent/BEAM/callback memory, sustained load, or a signed app.

**Accepted release operating envelope: retain default four, budget host headroom
beyond these observations for compilation/BEAM/callbacks, monitor aggregate
memory/pressure, and reduce admission or disable optional Code Mode on constrained
hosts.** Raising concurrency or deploying multiple daemons requires renewed
capacity review. There is no hard RSS enforcement/cgroup/rlimit in this change;
“64 MiB WASM memory” must never be advertised as process/aggregate RSS. This
explicit operational risk acceptance resolves the resource review, not by
claiming a nonexistent hard bound or changing published runtime code.

## Fresh build and gates

Only `sdk.tar.gz` and `quickjs.tar.xz` were copied from the previous verified
private build. The build script rechecked hashes, freshly extracted SDK/QuickJS,
and rebuilt guest/native into `/private/tmp/h-011-release-native-20261230`.
`READY` was written immediately after the successful build at **23:08:20 UTC**.

- Guest SHA-256: `0179a7b0b5c0ced1d7a7a09465e95e4909b22a6f747a33b3c21c601e1e4a08bf`.
- Release runner SHA-256: `2fde4c88755559410a103b6c151b67a11d6e6b2671d76025200c5a6d1c33d6e4`.
- `cargo test --locked`: **6 passed**, none failed/ignored.
- `cargo clippy --locked --all-targets -- -D warnings`: passed.
- `cargo fmt --check`: passed.
- `CODE_MODE_SLOW_TESTS=1 python3 native/code_mode/tests/protocol.py -v`:
  **31 passed in 440.998 seconds**, no skips, including actual 120-second
  blocked-host/incomplete-input deadlines and 121-second blocked-output exit 124.
- Existing runner smoke passed. Expanded smoke from parent commit `9c19378`,
  executed from a temporary copy without changing this branch's scripts, also
  passed pure JS, live fake callback and caught structured-error cases.

Local raw evidence: `/private/tmp/h-011-release-native-{build,rust-test,clippy,fmt,protocol,smoke,smoke-expanded,advisories,quickjs-mapping,rss}.log`;
requests/responses, mapping/measurement scripts and pinned SDK/release API data
under `/private/tmp/h-011-release-native-evidence/`. These are review-machine
paths, not shipped dependencies. No full H application, account, model provider,
real callback effect or published Hex artifact was used. Parent owns actual
Developer ID/JIT-entitlement, final notice assembly, notarization/Gatekeeper,
relocation/upgrade and other platform gates; unsigned evidence here is not a
signed distribution approval or security certification.
