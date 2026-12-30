# H v0.9.0 candidate handoff

> **Historical pre-tag handoff.** The status and gates below describe preparation.
> The [shared release ledger](../../../websites/shared/data/releases.yml) records
> publication on December 25, 2026, also confirmed in the
> [0.10.0 verification record](../../../websites/shared/docs/v0.10.0-promotion-preparation.md).
> See the [release-record index](../README.md) for later releases.

**Status: source candidate only. No tag, push, signing, publish, or website version promotion has occurred as part of this preparation.**

Base: `v0.8.0`. Scope: guarded Gemini tool-call thought-signature restoration, compaction-boundary remapping on new-session forks, source-module/style-guide refactoring, and aligned 0.9.0 source versions. See [candidate notes](release-notes.md), [appcast copy](appcast-notes.md), and [release procedure](../../releasing.md).

Before creating or pushing a tag, run the full pre-tag matrix from `docs/releasing.md` against a clean candidate, verify `v0.9.0` is unused and protected, check the exact SHA and artifact set, and obtain owner approval for that exact candidate and publication plan. Platform signing, notarization, Sparkle upgrade, mirror, installer and Hex checks are release gates, not implied by unit tests. Do not update either public site's release ledger until verified signed artifacts exist.

Publish core `hiness` on Hex **after** native release verification; publishing `h_setup` on Hex is a separate decision. The Hex command is intentionally left to the owner.
