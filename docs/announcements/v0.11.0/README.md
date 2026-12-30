# H 0.11.0 release preparation

**Status: 0.11.0 native release, Hex and both websites published and verified.**
Native publication took place December 29 at 23:59 UTC; independent verification
and website deployment completed December 30. The owner authorized H.app
publication after publishing Hex. The original preparation record below is
historical, not the current publication checklist.

Promotion commit `e6210fa80a40ca3f4b3f4ba8e88fb0a8848105c1` passed all five test
jobs and both Cloudflare deploys in
[pipeline 3262126002](https://gitlab.com/parlant-co/harness/-/pipelines/3262126002).
Both live domains, their install/release pages, checksums/installer links and the
latest Sparkle feed were verified at 00:14 UTC. No further owner publishing
command is required.

## Publication verification

The immutable tag is `5e616dc3832a93147f28108c970694a15b011b63` on both forges.
All 12 assets are published on [GitHub](https://github.com/parlant/harness/releases/tag/v0.11.0)
and [GitLab](https://gitlab.com/parlant-co/harness/-/releases/v0.11.0).
Both anonymous download sets passed trusted signatures, hashes, provenance,
notice, app-signing, notarization, stapling, Gatekeeper and signed-runtime checks.
The isolated public 0.10.0 -> 0.11.0 install preserved exact display-only history;
the new Sparkle enclosure verifies against the previous signed app key.

The tag's platform/test jobs passed; **its CI publish job remains failed** on
AppleDouble metadata handling. After checker correction `8d673a2` and 19 passing
regression tests, the unchanged original CI payloads were verified and published
through the existing release script. No tag or binaries were replaced. Details,
checksums, timing and manual-test limitations are in the
[publication record](../../../websites/shared/docs/v0.11.0-promotion-preparation.md).
Interactive Sparkle GUI relaunch and TCC permission persistence are not claimed.


## Native rollout update

- Hex API checksum: `b10415bd4801a9d4c5e94fbba4c575d399bfe91cdb9d0fc6f82798f32f1439f5`.
  All 190 files in the published tarball were byte-compared with the prepared
  source and matched. No core Hex files are changed by the native fixes; the
  package is not being replaced or republished.
- Patched the optional runner's exact `serde_json` dependency to 1.0.157. Fresh
  Rust/Clippy/format checks, all 31 protocol tests and expanded live-callback
  smoke passed. The final 109-entry native lock returned no OSV version matches.
  [Native advisory and resource disposition](native-review.md) records the
  separate QuickJS residual risk and the accepted default-four operating limit.
- Added reviewed, original third-party notice packaging for all 109 Cargo lock
  entries and linked QuickJS, WASI libraries/builtins and Rust runtime. Missing
  coverage fails closed; runtime notice validation works without build tools.
  [Notice review](../../../native/code_mode/notices/README.md) defines its scope.
- Native tag CI now requires all five test jobs, all three native targets,
  production signatures, Apple notarization configuration and the full seven
  payload assets before signing. No unsigned/missing-macOS publication path is
  accepted for this rollout. Rust is pinned to the reviewed 1.100.0 toolchain.
- Candidate `3fff1e3` built a complete macOS bundle and passed relocation,
  installer and archive-byte checks (5,854 regular files), including notices and
  live runner callbacks. Core integration with the patched runner passed
  **992 tests**, with one live-provider test excluded.
- Origin main was pushed at `3fff1e3`; GitHub mirrored the exact commit.
  Branch CI: [3262040937](https://gitlab.com/parlant-co/harness/-/pipelines/3262040937).
  Subsequent packaging-only hardening and production-signed checks precede the
  final tag. No new native artifacts or website promotion are claimed here.
- All five branch test jobs passed at `3fff1e3` in pipeline 3262040937.
  Production preflight subsequently Developer ID-signed and notarized H.app and
  the DMG with team `BXD32S4426`; Apple returned Accepted for both. Stapling and
  Gatekeeper passed. Completed ZIP and mounted read-only DMG both passed embedded
  provenance, 109-crate notice verification, BEAM/Scandir boot, helper filesystem
  smoke and signed WASM pure/live/error callback smoke. The preflight uses the
  `3fff1e3` bundle; it is not the final tagged artifact and will not be uploaded.
- Sparkle now extracts a fresh private copy from the checksum-verified archive;
  unverified framework overrides are rejected for production. JIT exceptions are
  restricted to `beam.smp` and `hi-code-mode`, not launchers, helpers or CLI tools.
  Final container checks cover app-ZIP metadata and notices as well as all three
  tarballs; DMG signatures, stapling and contents are checked on macOS.
- Local packaging regressions passed: **16 artifact-container tests**, **22 notice
  tests**, and **9 macOS packaging tests**. All run in website CI. Final tag CI
  still must rebuild and pass before the public assets are accepted.
- Approved artifact/rollout scope remains the 12 assets on both forges, signed
  H.app/DMG and Sparkle, followed by verified native download promotion on both
  sites. The already-published Hex version is retained. GUI permission
  persistence and interactive Sparkle relaunch must not be claimed from headless
  signing/upgrade checks; any remaining manual limits are recorded explicitly.

## Original pre-publication preparation record

The following sections retain the earlier blocked state and initial evidence.
They predate the owner's Hex publication and native-release authorization. Both
public native download sites remain on 0.10.0 until verified artifact promotion.


## Candidate and scope

- Version: **0.11.0** across core, web, installer, four bundled extensions and all
  three Rust packages/locks. Runner wire protocol is **v2**, independently of the
  package version; the public command protocol remains v1.
- Published base: `v0.10.0`, `60f9841057a7b2d5779248c3377268ea3b780db3`.
- Fresh runtime validation base: `8191c2507ab36ecb824b06e62982de524a177e02`.
  Reviewed the full non-merge log and diff scope from the published base, including
  superseded Code Mode work. The original sequential-plan preparation is historical:
  see [original preparation](original-preparation.md).
- This preparation updates release/Sparkle copy to the implemented live async
  bridge, documents candidate-only operator controls, prepares the 0.11.0 HexDocs
  overview, and adds release-page regression checks to website CI. It changes no
  runtime code or dependency lockfiles. The native bundle smoke now asserts the
  intended return-after-login redirect (`/login?next=%2Finbox`) and confirms the
  authenticated return to `/inbox`; its old `/login`-only assertion failed on the
  implemented browser-continuity feature.
- The exact candidate SHA is the preparation commit containing this handoff. Run
  `git rev-parse HEAD` from its clean checkout before approval. Checks below name
  their actual source revision; do not treat a base-revision run as an exact-final
  candidate run. Any further runtime/dependency change requires revalidation.

Copy: [release notes](release-notes.md), [Sparkle dialog notes](appcast-notes.md).
The Sparkle notes now have a regression test against the generated inline dialog;
a later website deployment cannot repair an appcast made from stale tagged notes.

## Fresh local evidence

December 29, 2026; macOS arm64, Elixir 1.20.5 / OTP 29.1.2 / Hex 2.8.0,
Rust/Cargo 1.100.0. All work used private worktrees, copied writable dependencies,
private `/private/tmp/h-011-final-*` builds, fake providers and disposable stores.
No paid model calls or real account stores were used.

These full suites ran against **8191c25**, before the documentation/test-only
preparation changes:

| Check | Result |
| --- | --- |
| Core format, warnings-as-errors compile, full serial tests with freshly built native runner | **992 passed, 1 live-LLM test excluded** |
| Web format/compile/full serial tests, including native-client case | **254 passed, no exclusions** |
| Installer format/compile/tests and docs-environment checks | **12 passed** |
| Editor Host / MultiCodex / Turn Metrics / Analytics extensions | **12 / 8 / 8 / 9 passed**; each `mix check` passed |
| Terminal / importer locked Rust tests | **247 / 3 passed** |
| Native runner locked Rust tests, all-target Clippy and format | **6 passed**, Clippy/format passed |
| Native subprocess protocol with slow tests | **31 passed**, including actual 120/121-second deadline/watchdog cases |
| Minimal-environment runner smoke | Passed |
| Core usage-rule docs and installer docs, warnings-as-errors | Passed |
| Core and installer Hex publish dry runs | Passed; nothing published |
| Tag-mode Hex tarball consumer smoke, `CI_COMMIT_TAG=v0.11.0` | Passed; no tag created |
| Core Hex audit | No retired/advisory packages; this does **not** audit native Rust dependencies |
| Both websites, `make verify` and `make verify-prod` | Passed; 34 developer-site and 8 app-site pages |
| Website release regressions / appcast regressions at base | **5 / 5 passed** |
| Installer regression script and website installer-copy equality | Passed |

The host Ruby 2.6 blocker is resolved using an owned disposable Linux amd64
`ruby:3.3-bookworm` container, Ruby 3.3.14, frozen Bundler 2.4.22 and Node 22.24.0.
No site lockfiles were rewritten. Dependency-only Msgpax warnings remain; project
warnings-as-errors checks pass. Stale copied installer/extension deps were refreshed
with locked resolution in the private worktrees, without changing lockfiles.

Preparation-specific regressions: **6 appcast tests passed**, including the new
0.11.0 live-call changelog assertion, with a disposable HOME and fixture keys.
Both sites passed normal/production verification again at preparation revision
`ee0dba93cd6fdbccb7234e73797a14766945ebe1`, including the five release-page tests;
public downloads stayed at 0.10.0. GitLab CI lint accepted that configuration with
no errors or warnings; lint does not run a pipeline.

A full macOS arm64 bundle built successfully from **8191c25**, with ad-hoc signing
only for relocated libraries. Its initial relocation smoke exposed the stale
login assertion described above. With only that smoke-script correction, the
complete relocation smoke passed, including authenticated web, offline model
configuration, extensions, persistence and guarded restart/shutdown. The separate
isolated install/activation/rollback smoke also passed. This is base-revision
local evidence, not a production-signed or final-tag artifact.

Final documentation/site/CI validation is recorded in the approval handoff after
this preparation commit. Full logs remain local under
`/private/tmp/h-011-final-{core,client,native,sites,bundle}-*.log`.

## Confirmed distribution blockers

1. **Native advisory disposition.** Public OSV queries of the runner's 109 registry
   lock entries returned three version matches for `serde_json 1.0.149`:
   `RUSTSEC-2026-0649`, `RUSTSEC-2026-0650` (fixed in 1.0.157), and
   `RUSTSEC-2026-0659` (fixed in 1.0.156). The helper does not enable `raw_value`
   and uses `Value`/string keys rather than boolean-key maps; exploitability was
   not established. Patch and re-gate, or record a reviewed applicability
   disposition. Do not describe the native dependency graph as advisory-clean.
   No other lock-entry matches were returned, including Wasmtime 52.0.1. QuickJS
   release-to-advisory commit mapping and SDK/toolchain clearance remain open.
2. **Incomplete third-party notices.** Bundles currently copy the QuickJS license,
   runner README and Cargo.lock, not complete transitive notices. Host metadata
   lists 102 third-party crates; 12 lack conventional standalone notice filenames.
   Assemble reviewed original texts/mappings, preserving LLVM exceptions, Unicode
   and Zlib obligations, plus notices for the linked WASI libc/compiler builtins
   and Rust runtime. Cover target-specific Linux dependencies and final H.app
   components. Do not treat a filename scraper or Cargo.lock as license coverage.
3. **Native resource review.** Effect-free probes observed about **84.94 MiB** peak
   RSS for one runner and **381.70 MiB** sampled aggregate for four retaining a
   filled 20 MiB typed array across a fake callback. These are observations, not
   worst-case bounds or an aggregate RSS policy; summed RSS can double-count pages.
   Review admission/memory behavior before distribution.
4. **Artifact/platform gates.** Complete all three target builds and relocation,
   fresh install, and previous-version upgrade tests. Verify the actual Developer
   ID/hardened-runtime runner inside H.app, required JIT entitlements,
   notarization/stapling, Gatekeeper, permission continuity and the signed
   **0.10.0 -> 0.11.0 Sparkle** upgrade. Standalone/ad-hoc source tests do not
   establish these results. The local macOS bundle build is additional evidence,
   not production signing or cross-platform approval.
5. **Exact-candidate CI and owner approval.** No pipeline has run for this final
   candidate. Obtain explicit owner approval of version, exact SHA, full artifact
   set and rollout plan before any push/tag, per [releasing](../../releasing.md).

Detailed native inventory, advisory records, hashes and measurements are local in
`/private/tmp/h-011-final-native-report.log` and adjacent evidence logs.

## Remote preflight, not publication evidence

Read-only GitLab/GitHub/Hex checks on December 29 confirmed:

- GitLab origin main is protected at `0c323242cbd9cb27bdc85af022283faa25f4a935`,
  whose pipeline `3249109284` passed. It does **not** validate the new candidate.
- `v*` tags require Maintainer access. `v0.11.0` is absent on both forges.
- Project runner `59890958`, `ms1-macos-arm64`, is online with tag
  `h-macos-arm64`; automatic macOS release builds are enabled.
- Protected release-signing, mirror-token and Apple signing/notarization variable
  names are configured. Both site environments have protected Cloudflare account
  and token variables. Presence does not prove validity or signer identity.
- GitHub source mirroring is enabled, finished, and reports no error.
- Latest GitHub native release has all 12 expected 0.10.0 assets. Hex latest is
  `hiness 0.10.0`; `h_setup` is not a published Hex package. No `HEX_API_KEY` CI
  variable is configured; the owner will publish core Hex manually.

## Approved rollout to request after clearing blockers

1. Approve the exact clean candidate, artifact set and this publication sequence.
   Push only approved refs; create one annotated `v0.11.0` at that SHA. Require
   branch/tag CI and source-mirror equality, including the native Code Mode gate.
2. Ship **12 assets on both forges**: three target tarballs; notarized DMG and
   signed app ZIP; stable/versioned installer archives; checksums/manifest and
   their two signatures; signed Sparkle appcast. Require the macOS job, production
   signatures and notarization rather than the pipeline's optional/unsigned paths.
3. Fetch all tag-specific assets anonymously from both forges. Verify trusted
   signatures, hashes, exact commit/target provenance, byte-identical mirrors,
   app signatures/notarization and the previous-app-key Sparkle enclosure.
4. Promote both sites only after verified native downloads. Update the shared
   ledger, actual native publication date, current install examples and release
   regression constants together; retain historical tag-pinned URLs. Rebuild and
   approve rendered pages; deploy both Cloudflare sites via protected main and
   verify live install/release links. Replace source-candidate labels only when
   those capabilities are in the verified published artifacts.
5. **Owner runs Hex last**, from a clean verified tag, using the command below.
   Then verify Hex/HexDocs 0.11.0, source links, dependency resolution and embedded
   boot in a disposable consumer; align public README/manual/ledger Hex links to
   the confirmed publication and deploy both sites again. Native and Hex dates
   are independent. `docs/hexdocs.md` already targets 0.11.0 so the new package
   does not inherit the previous stale overview-version problem.

```sh
# In a clean checkout of the verified v0.11.0 tag; publishes hiness + HexDocs.
export MIX_BUILD_PATH="$(mktemp -d /private/tmp/hiness-011-hex.XXXXXX)"
git describe --tags --exact-match  # must print v0.11.0
git status --short                # must be empty
MIX_ENV=dev mix deps.get --check-locked
MIX_ENV=dev mix hex.publish
```

Keep the final confirmation/OTP interactive. Authenticate with
`mix hex.user auth` if required. Do not run this before the release gates pass.
Publishing `h_setup` on Hex is a separate, unapproved first publication; native
`.ez` assets are included in scope. No social/article publication is authorized
by this preparation.
