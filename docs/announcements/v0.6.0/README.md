# H 0.6.0 publication package

> **Historical preparation and editorial drafts.** The status and unchecked gates
> below describe the pre-tag stage. The [shared release ledger](../../../websites/shared/data/releases.yml)
> records 0.6.0 publication on December 1, 2026; it does not establish publication
> or approval of this article or social copy. See the [release-record index](../README.md)
> for later releases.

Status: **draft, awaiting owner approval**. The notes and social copy describe the candidate at the repository `HEAD` after `v0.5.3`. They do not state that 0.6.0 is tagged, published on Hex, or available as a download. Follow [the release procedure](../../releasing.md); do not publish from this directory.

## Confirmed source scope

- The tracked core, web, installer, bundled extension, and Rust client build versions are `0.6.0`. The tag-mode Hex smoke will enforce `v0.6.0` against the core, web, and installer Mix versions.
- `H.Daemon.WorkspaceScan` progressively streams local directory rows through Scandir. The current candidate uses Scandir 0.2.0's bounded in-memory cache and keeps filtering, deadlines, catalog counts, project probes, backpressure and admission in Elixir. The Workspace page can render the first batch before enrichment completes and reuses the shared Inbox session UI.
- The daemon exposes a stock model catalog independently of configured providers. The web UI has provider settings and model selection. The OpenRouter route supports `openrouter/auto`, preserves validated OpenRouter reasoning details across later tool turns, and records provider-reported model and valid cost fields. Read [`docs/providers.md`](../../providers.md) for routing, privacy, cost and stream limits.
- `hiweb` has startup-loaded web extension slots and routes. The candidate bundles `turn_metrics` and `analytics`; analytics builds local session indices and CSP-compatible Vega-Lite views. Extensions remain optional packages rather than part of core session transitions.
- The Inbox adds working-directory, tag and text filters and offers `+ New` inside an empty filtered existing folder. Session creation and session Agent settings share a vertical-tabbed dialog with Provider/Model/Thinking selection and a conditional existing `AGENTS.md` editor (`GET/POST /api/v1/workspaces/agents`).
- File review uses a reusable `HWeb.FilePane` component for both `/sessions/:id/review` (starting on the Files tree with wrap on by default, safe Markdown via a compile-time representation registry, and 64 KiB read-only byte paging for oversized working-tree UTF-8 files) and read-only side-by-side conversation review panes opened from `workspace:` links or `/review <file>`.
- `/settings/accounts` uses a two-pane vertical-tabbed layout with official local SVG provider logos, cleaned-up API-key profile cards, integrated Codex device accounts, and a live `POST /api/v1/provider-accounts/credits` (`allow_credits`) toggle shared with the Agent settings / New session dialogs and wired into `H.Provider.AccountPolicy` / `MultiCodex`.
- Faster session opens and orientation: asynchronous `LLMDB` warm-up on boot, latest-only document pruning in `H.Storage.Engine`, leaner disconnected `SessionLive` mounts, a delayed app-wide LiveView loading bar, and a persisted `summary` document (`H.Session.ContextSummary`) displayed in the session sidebar and auto-shown (toggleable) in tool-heavy transcripts.
- Both `hiness.dev` and `hiness.app` footers display the shared H mark alongside `hiness.dev · CLI & Manual`, verified by `websites/shared/scripts/verify_footer.rb`. The Workspace page adds media previews and a directory filter. The release bundle includes the extension artifacts from [`scripts/build-bundle.sh`](../../../scripts/build-bundle.sh).
- Req transport failures recognized as transient enter the provider retry policy owned by `H.Session.Server.Generation`; no claim here expands the persisted retry boundary described in [`docs/architecture.md`](../../architecture.md).

Evidence range: `git log --no-merges v0.5.3..HEAD` and the linked source files as of the approved candidate SHA. Before tagging, record that SHA here and repeat the gate if it changes.

## Files

- [`release-notes.md`](release-notes.md): proposed GitLab/GitHub release copy and site highlights.
- [`article-package.md`](article-package.md): editorial direction, full ~1,220-word article draft, and publish-gate checklist for `www.lukasrieder.com`; staged here because that checkout is read-only for this task.
- [`linkedin.md`](linkedin.md): LinkedIn draft derived from the article draft.
- [`elixir-forum.md`](elixir-forum.md): Elixir Forum draft derived from the article draft.

## Pre-publication checklist

- [ ] Owner approved SemVer 0.6.0, the final candidate SHA, scope and expected native/Hex artifact set.
- [ ] All checks in [`docs/releasing.md`](../../releasing.md) passed on that SHA, including supported native targets and the macOS signed upgrade path.
- [ ] `v0.6.0` is protected and unused; origin and mirror credentials, CI runners, release signing, Developer ID/notarization, Sparkle and Hex publishing settings were confirmed without exposing values.
- [ ] GitLab origin and GitHub mirror show the same commit and tag after approval.
- [ ] Native artifacts, manifests, signatures, checksums, notarization, Sparkle enclosure and install/upgrade paths were verified from both public forges.
- [ ] The exact `hiness` version, HexDocs source links and a clean consumer install were verified after Hex publication. `h_setup` on Hex was either separately approved and verified or explicitly left unpublished there.
- [ ] Only after those checks, the shared site record and versioned download examples were changed from 0.5.3 to the actual release. Both sites passed local and production verification, received rendered-content approval, deployed, and were checked live.
- [ ] The personal-site article contract passed. The final screenshot, exact testimonial and approved attribution, captioned/transcribed video or interview, and two live internal depth links are present. Lukas approved the rendered article before its separate deploy.
- [ ] The live article canonical URL and release links were checked before the LinkedIn and ElixirForum drafts received separate approval.

## URLs that must be confirmed, not assumed

- GitLab release: `https://gitlab.com/parlant-co/harness/-/releases/v0.6.0`
- GitHub release: `https://github.com/parlant/harness/releases/tag/v0.6.0`
- Hex package: `https://hex.pm/packages/hiness/0.6.0`
- HexDocs: `https://hiness.hexdocs.pm/` with version/source links resolving to `v0.6.0`
- H site release/download pages on `hiness.dev` and `hiness.app`
- Personal article canonical URL, selected after editorial review

These are checklist targets until each endpoint and its expected content are observed after publication.
