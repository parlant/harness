# H 0.11.0 publication record

**Published:** native assets and Hex/HexDocs on December 29, 2026; independent
download verification and both website deployments completed December 30.
This summary reflects the checked-in evidence at `4cebf8a`, not a new online check.
No further publishing command is outstanding for this release.

- [Release notes](release-notes.md) · [Sparkle dialog copy](appcast-notes.md)
- [Full publication, upgrade and live-site evidence](../../../websites/shared/docs/v0.11.0-promotion-preparation.md)
- [All release records](../README.md) · [Procedure for future releases](../../releasing.md)

## Published source and artifacts

- Annotated `v0.11.0` on both forges peels to
  `5e616dc3832a93147f28108c970694a15b011b63`; the tag has not moved.
- [GitLab](https://gitlab.com/parlant-co/harness/-/releases/v0.11.0) and
  [GitHub](https://github.com/parlant/harness/releases/tag/v0.11.0) each published
  all 12 assets at 23:59 UTC on December 29: three target bundles, DMG, app ZIP,
  stable/versioned installer archives, checksums and manifest with signatures,
  and Sparkle appcast. Independent anonymous downloads matched across mirrors
  and passed trusted signatures, hashes, provenance and notice checks.
- The owner published [hiness 0.11.0](https://hex.pm/packages/hiness/0.11.0) and
  [HexDocs](https://hiness.hexdocs.pm/0.11.0/overview.html) at 23:04:42 UTC, before
  authorizing native publication. All 190 packaged files matched the prepared
  core sources. Native-only fixes did not replace or republish Hex. Tarball SHA-256:
  `b10415bd4801a9d4c5e94fbba4c575d399bfe91cdb9d0fc6f82798f32f1439f5`.
- Promotion commit `e6210fa80a40ca3f4b3f4ba8e88fb0a8848105c1` passed all five test
  jobs and both Cloudflare deploys in
  [pipeline 3262126002](https://gitlab.com/parlant-co/harness/-/pipelines/3262126002).
  Both live domains, install/release pages, checksums/installer links and the
  latest Sparkle feed were verified at 00:14 UTC on December 30.

## CI publication exception

All five tag test jobs, all three native bundle jobs and the installer archive
passed in [pipeline 3262062673](https://gitlab.com/parlant-co/harness/-/pipelines/3262062673).
**The tag's CI publish job failed before upload** on AppleDouble metadata
handling; the pipeline is not recorded as green. Checker correction `8d673a2`
passed 19 regression tests and the original CI app ZIP. The unchanged original
payloads were then verified and published through the existing release script.
No tag or binary payload was replaced, and tag CI was not rerun with different code.

## What the verification establishes

Completed signed apps and DMGs passed Developer ID, hardened-runtime,
notarization/stapling, Gatekeeper and headless BEAM/Scandir, helper and Code Mode
smoke checks. The isolated public **0.10.0 → 0.11.0 shell-installer upgrade**
preserved exact display-only history. The new Sparkle enclosure verified against
the previous signed app's key; bundle ID, feed URL and key were unchanged.

These checks do **not** establish interactive Sparkle installation/relaunch,
protected-folder/TCC permission persistence, active or ambiguous-effect upgrades,
all-supported-macOS coverage, or downgrade safety. Tests used disposable homes
and stores, without real providers. The full record distinguishes headless
compatibility from GUI behavior. No social/article or first `h_setup` Hex
publication was performed.

## Historical preparation and review

- [Pre-publication records](pre-publication.md): the later live-bridge candidate,
  its local test matrix, initial blockers and pre-tag rollout updates. Preserved
  as stage-specific evidence, not outstanding tasks.
- [Original preparation](original-preparation.md): the superseded sequential-plan
  candidate, whose API and test counts do not describe the shipped live bridge.
- [Native review](native-review.md): the December 29 advisory/resource disposition,
  including accepted QuickJS residual risk and default-four operating limit.
  It is not an independent security certification or signed-artifact approval.
