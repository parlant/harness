# H 0.8.0 candidate handoff

> **Historical pre-tag handoff.** The authorization status and gates below are
> preserved as recorded, not current publication status. The
> [shared release ledger](../../../websites/shared/data/releases.yml) records 0.8.0
> publication on December 23, 2026. See the [release-record index](../README.md).

**Status: source candidate only. No tag, push, signing, publish, or website version promotion has been authorized.**

Base: `v0.7.2`. Scope: HTTPS-only, JSON-response `hi-mcp` CLI, bundle and installer wiring, documented native MCP proposal, and aligned 0.8.0 source build versions. No session storage migrations or native per-MCP-call approvals. See [candidate notes](release-notes.md), [appcast copy](appcast-notes.md), and [release procedure](../../releasing.md).

Before approval, record the final clean candidate SHA and run the complete `docs/releasing.md` pre-tag matrix, including full app, web, installer, Rust, Hex/package, site, and supported-platform bundle gates. Confirm `v0.8.0` is unused and protected; verify signing, notarization, Sparkle, runner, mirror, and Hex publishing readiness without exposing credentials. Require the previous signed H.app upgrade path and a relocation/install smoke of the bundled `hi-mcp` CLI. Neither previous passing unit tests nor a local version bump satisfy the full gate.

Expected full native release after approval: three target tarballs (`linux-x86_64`, `linux-arm64`, `darwin-arm64`); signed/notarized macOS DMG and app ZIP; `h_setup.ez` and versioned installer archive; signed checksums and manifest; appcast. Core `hiness` on Hex follows verified native publication. Publishing `h_setup` on Hex requires a separate decision. Keep the existing site release ledger and download examples unchanged until public artifacts are verified on both forges.

**Stop for owner approval of version, exact candidate SHA, artifact set, and publication plan before creating any tag or pushing any repository.** If the SHA changes, repeat the gate and approval.
