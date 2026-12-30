# H v0.10.0 release handoff

**Status: published.** Native artifacts were published on December 25, 2026;
the owner published hiness 0.10.0 and HexDocs on December 26. Release tag
`v0.10.0` points to `60f9841057a7b2d5779248c3377268ea3b780db3`. Both sites were
promoted to 0.10.0 during that rollout; [0.11.0](../v0.11.0/README.md) later
superseded it as the advertised release. See the
[verification record](../../../websites/shared/docs/v0.10.0-promotion-preparation.md)
for publication and testing evidence.

## Preparation record

The sections below preserve the pre-tag preparation evidence and gates as recorded at that time. They are historical, not outstanding publication tasks.

- Base: `v0.9.0` (`1c9cb56c7f5f29e8e4891a4b2c98f938127882c4`).
- Reviewed source: all ten non-merge commits and the full diff through main `75ff6a2` (102 files), not just the latest commit. Preparation changes only aligned versions and this announcement package.
- Version: **0.10.0**, a pre-1.0 minor for new development/UI capability and source-helper incompatibilities. Root, web, installer, four bundled extensions, and both Rust package manifests/locks are aligned. Dependencies and runtime code are unchanged by preparation.
- Copy: [release notes](release-notes.md) and [Sparkle appcast notes](appcast-notes.md). Research proposals are not advertised as implemented features.

## Local evidence

Elixir 1.20.5, OTP 29.1.2, Hex 2.8.0 on macOS. Dependencies are writable copies, never shared symlinks. Builds use separate agent-owned `/private/tmp/h-release-010-20261225-*-build` paths; tests use fake providers and disposable stores. Command logs live outside the tree at `/private/tmp/h-release-010-20261225-checks/`.

Checks completed before this preparation commit:

- Root: locked dependency resolution, `mix format`, format check, warnings-as-errors compilation, full `mix test --no-start`: **745 passed, 1 excluded**.
- Web: locked dependency resolution, format check, warnings-as-errors compilation, full `mix test --no-start`: **212 passed, 1 excluded**.
- Installer: format check, warnings-as-errors compilation, full `mix test --no-start`: **11 passed**.
- `git diff --check`: passed.

Docs (including usage rules), Hex audit/dry-runs/tag-mode smoke, Rust checks, and Python/JS checks are being run separately; their final results and the exact preparation SHA must accompany the handoff. This file does not claim those gates passed. Root/web compilation emitted existing dependency warnings (including Msgpax's unused `Bitwise` require), but project warnings-as-errors compilation passed. Public Hex resolution reported an expired local authentication session and continued anonymously; no authentication state was changed.

## Parent/operator gates

The parent reports `v0.10.0` unused on origin, GitHub, and Hex; protected `v*` tags; online runners with macOS automatic builds enabled; production signing/notarization/mirror configuration; and green main `75ff6a2` CI. These are parent-reported preflight checks, not independently revalidated here. The parent also confirms v0.9.0 publication on December 25, 2026; the public site ledger still points to 0.8.0 and is intentionally untouched by this preparation.

Run branch CI against the exact clean preparation SHA, then apply the [release procedure](../../releasing.md). Publication and platform checks remain owner/parent work: signed native bundles for Linux x86_64, Linux arm64, and Darwin arm64; macOS DMG/app ZIP and signed Sparkle feed; versioned and stable installer archives; signed checksums and manifest; core `hiness` Hex package/docs after native verification. Publishing `h_setup` on Hex is a separate decision. Verify fresh install, upgrade from the prior signed build, Gatekeeper/notarization, download provenance, and both forge mirrors. Local tests do not establish those results.

The parent handles approval, CI, tagging/publication, and public download verification. A separate child handles site promotion only after verified artifacts exist. Record the exact SHA and final check results in the handoff; do not treat this source version as a published download or promote the sites early.
