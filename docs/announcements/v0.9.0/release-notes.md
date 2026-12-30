# H v0.9.0 — release candidate

> **Historical candidate notes.** “Not yet published” below describes preparation.
> The [shared release ledger](../../../websites/shared/data/releases.yml) records
> publication on December 25, 2026. See the [historical handoff](README.md).

Base: v0.8.0. This source candidate is **not yet tagged, published, or available as a verified download**. Keep the public release ledger and download links at the last verified release until artifacts are checked.

## Session-history fixes

- Gemini history replay now restores a saved tool-call thought signature only when the model, original call ID, name, and decoded arguments match the committed call. Sanitized arguments and mismatches fall back to the existing encoder. This repairs a confirmed replay-loss discrepancy; it does **not** establish that missing signatures caused any particular `MALFORMED_RESPONSE`, and no live-provider recovery is claimed.
- New-session forks remap compaction `kept_from_id` references to the copied entry IDs. The source branch remains unchanged. A regression test compares the projected source and forked context. Previously created new-session forks may still contain stale boundaries; this change does not migrate them.

This release also contains source-module and style-guide restructuring. No new persistence or transport dependency is introduced. Test coverage uses fake providers and disposable stores. See [the release procedure](../../releasing.md) for publication and platform verification gates.
