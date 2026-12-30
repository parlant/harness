# H 0.11.0 release candidate handoff

> **Historical, superseded preparation.** The status, protocol version and gates
> below belong to the original sequential-plan candidate, not the published live
> bridge. See the [completed publication summary](README.md) and
> [later pre-publication records](pre-publication.md). “Remain on 0.10.0” describes
> that earlier stage. This document is not a current Code Mode contract; use the
> [consolidated guide](../../architecture/code-mode.md).

**Status: original candidate superseded by subsequent work; not approved for
tagging or publication.** The evidence below describes the original preparation.
Progressive discovery and concurrent main changes require a fresh exact-SHA release
validation; see `docs/architecture/code-mode.md` for current discovery behavior. No push,
release tag, signing, notarization, publication or website promotion was performed.
Public release records remain on 0.10.0.

## Candidate scope

- Published base: `v0.10.0` (`60f9841057a7b2d5779248c3377268ea3b780db3`), matching
  the tracked public release ledger. Reviewed the full non-merge commit range,
  including branch triage, navigation, OTP/module refactoring and Code Mode.
- Proposed version: **0.11.0**, a minor release for new Code Mode and branch/UI
  capabilities. Undocumented source helper changes are called out explicitly.
- Main's module decomposition (`61c1a25`) was reconciled with Code Mode in
  `ca66e00`; main was fast-forwarded, preserving all existing uncommitted web work.
- Existing web rename/action-menu work was reviewed/tested and committed as
  `3d29595`; minified tracked CSS was regenerated through the normal build script.
- Integration review caught a lost consumed-steer inbox event at Code Mode
  settlement; `c2303b3` fixes it and adds a regression test.
- Source versions align at 0.11.0 for core, web, installer, four bundled extensions,
  both clients and the new native runner, including Cargo locks. Runner ABI/plan
  version remains 1 independently of the package version.
- Release audit found Mint 1.12.1 affected by EEF-CVE-2026-155482 / CVE-2026-155482.
  All tracked locks (including extensions/example) now select compatible 1.12.2;
  root/web audits pass. No new Hex dependency was introduced.
- Native CI now runs the source-built Code Mode protocol tests, and native
  publication depends on that gate. Linux builders explicitly install Perl for
  `shasum`. This CI job has not yet been run on the forge.

Copy: [release notes](release-notes.md), [Sparkle notes](appcast-notes.md).
The exact candidate SHA is the preparation commit containing this handoff; record
`git rev-parse HEAD` from its clean checkout before approval. Later changes require
revalidation and new approval. Evidence below was gathered from the candidate
content before this documentation commit, not a signed artifact or remote CI run.

## Local evidence — macOS arm64, Elixir 1.20.5 / OTP 29

Private copied dependencies and build paths under `/private/tmp/h-release-011-*`
(and existing owned Code Mode build paths); fake providers/disposable stores.
Logs remain outside the repository under `/private/tmp/h-release-011-*.log`.

| Check | Result |
| --- | --- |
| Core format, warnings-as-errors compile, full serial tests with real runner enabled | **848 passed, 1 excluded** |
| Web format/compile/full serial tests | **251 passed, 1 excluded** |
| Installer format/compile/tests | **12 passed** |
| Editor host extension | **7 passed** |
| MultiCodex extension | **8 passed** |
| Turn metrics extension | **8 passed** |
| Analytics extension | **9 passed** |
| Terminal locked Rust tests | **243 passed** |
| Import locked Rust tests | **3 passed** |
| Native runner release tests / subprocess protocol groups | **3 / 12 passed** |
| Native runner Clippy, Rust format checks, minimal-environment runner smoke | Passed |
| All three Rust package versions via locked cargo metadata | **0.11.0** |
| Core docs including usage rules, installer docs | Passed, warnings-as-errors |
| Core and installer Hex publish **dry runs** | Passed; nothing published |
| Tag-mode Hex tarball consumer smoke (`CI_COMMIT_TAG=v0.11.0`) | Passed; no real tag created |
| Root/web Hex audit after Mint patch | No advisories or retired packages |
| Installer Python regression script | Passed |
| Appcast generator tests | **5 passed** |
| Install script / website copy equality | Passed |
| Web CSS build; diff whitespace checks | Passed |

Earlier Code Mode evidence also includes actual child-BEAM SIGKILL recovery,
unsafe-effect ambiguity/non-replay, Port-owner cancellation and admission bounds.
Those tests are included in the final core suite. Concurrent test runs previously
exposed timing-sensitive existing tests; final core validation used `--max-cases 1`.
Terminal all-target Clippy has an existing `hi-exec.rs` test-module-order lint;
the changed `hi`/library targets pass, and all terminal tests pass.

## Outstanding gates — do not publish yet

1. Website verification is **blocked locally**: system Ruby 2.6 cannot find the
   Gemfile.lock's Bundler 2.4.22. The first site's CSS build passed, Jekyll did not.
   Neither site's full verify/verify-prod gate is claimed. Use the pinned Ruby CI
   environment and locked installs; do not rewrite Gemfile locks to bypass it.
2. Run branch CI on the exact clean candidate, including the new Linux native
   runner job. Remote version availability/tag protection, runner readiness,
   signing/notarization/Sparkle/mirror/Hex settings have **not** been revalidated.
   `v0.11.0` is unused locally only.
3. Build, relocate, install and smoke complete native bundles on Linux x86_64,
   Linux arm64 and macOS arm64. The signed/notarized H.app and previous signed
   0.10.0 upgrade path remain untested. No native release artifact was produced.
4. Review the runner's supply-chain advisories and complete transitive license
   notices before shipping; measure aggregate native RSS and verify hardened
   runtime behavior on the actual signed app. No OS sandbox or independent
   escape/security certification is claimed.
5. Follow [the release procedure](../../releasing.md). Obtain explicit owner
   approval of **version, exact SHA, artifact set and publication plan** before
   any tag or push. Default-branch pushes can deploy sites; tag pushes publish
   native assets automatically.

Expected approved release: three target tarballs; signed/notarized macOS DMG and
app ZIP; stable/versioned installer archives; signed checksums and manifest;
Sparkle appcast. Core `hiness`/HexDocs publication follows verified native assets.
Publishing `h_setup` on Hex is a separate decision. Promote websites only after
verified downloads, signatures, mirrors and the update path are available.
