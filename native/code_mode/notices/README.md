# Code Mode notice review and packaging

Scope: the **Code Mode runner**, not a compliance inventory of all H.app/OTP/TUI
components. Existing bundle notices remain unchanged. This inventory is a
conservative source/dependency superset, **not a linker SBOM, legal opinion,
advisory clearance, or release approval**. No SDK/compiler binaries are shipped.

## Implemented gate

`scripts/package-code-mode-notices.py` requires Python **3.11+** (stdlib only).
It runs `cargo metadata --locked --offline` both unfiltered and with the selected
native `--filter-platform`, and reads the checked-in lockfile. Bundle staging
first runs `cargo fetch --locked` **without a target filter** so a clean build has
non-host source packages too. Packaging itself never fetches notices or executes
crate build scripts. It does not need `HI_CODE_MODE_GUEST`.

The assembler checks exact name/version/source/checksum/license-expression
coverage against `review.json`, verifies original crate notice/excerpt bytes,
and emits only the applicable reviewed versions. The target graph marks
`in_target_metadata_graph`; all **109 third-party lock entries** are included,
including optional/build/Windows entries and Linux `memfd`/`linux-raw-sys` even on
macOS. These flags describe Cargo metadata, not actual linked code. Missing
coverage, changed source attribution, unsupported targets/toolchain, or changed
guest SDK/source/compile inputs aborts assembly before publication. This is deliberately
not an SPDX-expression parser or a filename scraper that declares completeness.

Output `share/code-mode/notices/` contains:

- `manifest.json`: exact versions, expressions, checksums, target membership,
  explicit family mappings, source URLs and SHA-256 values;
- `Cargo.lock`: the actual build's lockfile;
- `texts/<sha256>.txt`: original UTF-8 notice bytes, deduplicated by content;
- `THIRD-PARTY-NOTICES.txt`: all those texts in deterministic hash order.

Each original source excerpt has `source_sha256` for the whole source file and
`source_byte_range` (zero-based, end-exclusive). `sha256` hashes the preserved
notice bytes. Archive notices identify their archive/member in `source_url`.
No timestamps, absolute paths or host tool output enter the result. Files are
staged in a fresh sibling directory, verified, then renamed. The relocated bundle
smoke verifies the shipped manifest/texts without Cargo/Rust. This detects
missing/corrupted packaging; it is not an authenticity/signature replacement.

## Reviewed original sources and decisions

Review performed 2026-12-30 for the recipe at `ec0f0e4`:

### Cargo crates

- Original registry `.crate` archives: every reviewed archive SHA-256 was compared
  with Cargo.lock (and every notice's original bytes checked inside its archive).
  The full crate URL and checksum are retained. The docs.rs source URLs identify
  the same crate version/member; packaging uses local verified bytes, not HTML.
- Keep **all** distributed LICENSE/LICENCE/COPYING/NOTICE/COPYRIGHT/UNLICENSE
  texts, not a synthesized generic MIT grant. OR alternatives are retained, not
  pruned. Preserve LLVM exception text and `unicode-ident`'s **AND Unicode-3.0**
  license, `foldhash` Zlib terms, BSD and copyright notices.
- Review also preserves inline third-party attribution, notably libm Sun/Arm math
  notices, futures-channel's Dmitry Vyukov BSD queue, serde_json's Alexander
  Huszagh lexical attribution, Rust-derived bumpalo code and Wasmtime's inline
  third-party notice. Some source/test attribution is included conservatively.
- Exactly twelve absent-file mappings: cranelift-assembler-x64,
  cranelift-assembler-x64-meta, cranelift-bitset, cranelift-isle,
  cranelift-srcgen; pulley-interpreter, pulley-macros;
  wasmtime-internal-component-util, wasmtime-internal-core,
  wasmtime-internal-jit-debug, wasmtime-internal-jit-icache-coherence,
  wasmtime-internal-versioned-export-macros. These are **exact versions**, not
  wildcard name-prefix permissions. Their `.cargo_vcs_info.json` all identifies
  Wasmtime commit `f2806c6e85233af950703a0b7df4a804458563ed` (v52.0.1).
  That official repository LICENSE was fetched and verified identical to the
  Wasmtime crate LICENSE (SHA-256
  `268872b9816f90fd8e85db5a28d33f8150ebb8dd016653fb39ef1f94f2686bc5`).
  It is Apache-2.0 **WITH LLVM-exception**, not plain Apache-2.0. Workspace paths
  and VCS commit are checked at packaging time.
- The current `serde_json` 1.0.149 and separately reviewed **1.0.157** original
  archives/notices are both allowlisted. Only the version in the actual lockfile
  is emitted. This accommodates the parent's security update without editing
  this worktree's lockfile. Other updates require a new explicit review.

### Guest: QuickJS and WASI SDK linked libraries

- QuickJS 2026-06-04 official archive SHA-256
  `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`:
  original LICENSE **and per-file original notices**, including newer Bellard /
  Gordon years and dtoa. Original archive was used, not patched build files.
- WASI SDK 35 tag resolves to
  `cd0673eeb91c404ee808e4215dbc157ee9a5cca4`; its official `src` gitlinks pin
  wasi-libc `1b72a152edb329d7b8400d03d5db85ede3dd13ac` and LLVM
  `5b10d2d74929eae78912771222c9855af97496f4`. The existing runtime build script
  pins architecture-specific official SDK archive hashes; the notice gate pins
  the guest SDK/source/compile recipe hash, so source/SDK/flags changes require review.
- wasi-libc source fetched from that exact official gitlink (bounded archive,
  SHA-256 `72699965d68c58ec9612c47ca026c1401cd413cfa7d49c1524928e82a392001c`).
  Retain top-level multi-license terms, cloudlibc BSD, musl COPYRIGHT,
  musl-fts COPYING/NOTICE, allocator public-domain/MIT notices, and original
  inline libc/math/headers notices (including Sun/Arm terms). Tests/tools are
  excluded. `emmalloc.c` references Emscripten MIT/NCSA terms: preserve both from
  official Emscripten 4.0.10 LICENSE in addition to its original inline notice.
  This covers the libc/CRT actually available to the guest with conservative
  overcoverage; it does not assert every included libc function is linked.
- compiler-rt: full LICENSE.TXT (including legacy terms), CREDITS.TXT and original
  source notices for the SDK wasm32 builtins archive's objects plus root headers
  and wasm32 sources, pinned to the SDK LLVM gitlink. The observed SDK archive
  object names are recorded. LLVM exception is retained. No Clang, LLD, SDK
  sysroot, compiler executable or SDK archive goes into the notices output.

### Native Rust runtime/std

- **rustc 1.100.0**, commit
  `0ef1bc386059596dada8fb65b50425aab2ea637a` only, for the four supported
  macOS/Linux GNU arm64/x86_64 metadata targets. `rustc -vV` must match both
  release and commit. This does not bless arbitrary patched std distributions.
- Original official COPYRIGHT, MIT, Apache, Unicode-3.0/BSD terms and Rust
  license-metadata.json; in-tree runtime notices, compiler-builtins combined
  MIT **AND** Apache/LLVM terms, bundled libm notices, stdarch/portable-simd
  notices and relevant original vendored dependency notices. Rust's std deps
  differ from the runner's Cargo.lock and are recorded separately with their
  own crate checksums. Runtime/build/test dependency overcoverage is intentional.
- Sources came from the matching local rust-src; official raw source notices
  were then hash-compared at the pinned commit. Backtrace notices resolve via
  Rust's gitlink `d902726a1dcdc1e1c66f73d1162181b5423c645b`, not an invalid path
  through a Git submodule. Compiler-rt credits/license and libunwind terms use
  Rust's own LLVM revision `7738295178045041669876bf32b0543ec8319a5c`, separately
  from the WASI SDK LLVM. The std library Cargo.lock is retained for provenance.
- Supported host std dependencies are covered conservatively. Unrelated SGX,
  UEFI, VEX-only crates without notices are not asserted covered or distributed.
  System libraries/dynamic-library rebundling retain their separate existing
  bundle process/review. This gate does not cover musl/static-CRT targets or
  custom `-Zbuild-std`, custom sysroots, or alternative Rust runtimes.

## Updating / checking

Do not regenerate the review by trusting a filename match or license expression.
Inspect new archive/source notices, additional embedded notices and source-family
provenance; retain original bytes and record URL plus hashes. Add exact reviewed
versions to `review.json`. A checksum/version change must not silently reuse the
old crate's copyright. Toolchain changes need runtime/std dependency review too.
A guest-recipe change needs linked guest/runtime-input review and a new recipe
hash. Fetch source/license material only from pinned official sources with
bounded downloads; no global license tool or new project dependency is needed.

```sh
python3 -B scripts/test-package-code-mode-notices.py -v
cargo fetch --locked --manifest-path native/code_mode/Cargo.toml
python3 -B scripts/package-code-mode-notices.py /path/to/new/notices
python3 -B scripts/package-code-mode-notices.py --verify /path/to/new/notices
# Metadata-only platform checks do not compile or execute a Linux runner:
python3 -B scripts/package-code-mode-notices.py --target x86_64-unknown-linux-gnu /path/to/new/linux-notices
```

Local evidence: 22 disposable fixture tests, actual full-lock assembly on macOS
arm64 and target-filtered metadata for both Linux GNU architectures and macOS
x86_64. Linux target graphs include memfd/linux-raw-sys; macOS includes mach2.
The build-bundle notice staging stanza is exercised by a fake Cargo/rustc CLI
integration test and verified after relocation with no compiler on PATH.
Actual Linux builds/runs, production signatures, final tarball/app inspection
and the parent's full bundle gates remain required; cross-target metadata checks
are not claims of platform shipping verification.
