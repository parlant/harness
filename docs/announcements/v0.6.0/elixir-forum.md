---
kind: forum-draft
channel: elixir-forum
release: 0.6.0
review_status: awaiting-human-review
publication_requires: verified-hex-native-sites-and-article
derived_from: docs/announcements/v0.6.0/article-package.md
---

# H 0.6.0: separate lifetimes for sessions, Workspace scans, and optional hiweb views

> **Historical forum draft.** Preserved from the 0.6.0 preparation, not approved
> publication copy or evidence of a live post. See [package status](README.md).

Hi Elixir Forum,

I'm preparing H 0.6.0. H is a local Elixir/OTP daemon for coding-agent sessions, paired with a Rust terminal client (`hi`) and a Phoenix LiveView workbench (`hiweb`).

I wrote up the workflow and ownership trade-offs behind this release: starting a run in the terminal, closing that client, and continuing in the browser without treating OTP supervision as durability or letting UI state become session state.

The core boundaries in H 0.6.0:

- **Durable decisions vs. replaceable clients:** Recognized transient Finch/Mint and provider failures become persisted sleeping tasks with deadlines in `H.Session.Server.Generation` before a timer arms (transport-level retries are disabled). Interrupted safe reads can run again; interrupted unsafe tools (`write`, `edit`, `bash`) stay interrupted instead of replaying automatically after a restart.
- **Model catalog vs. account vault:** A read-only stock model catalog is exposed independently of configured provider accounts. For OpenRouter Auto, H preserves bounded, validated `reasoning_details` across supported tool turns and records provider-reported model and valid cost fields as transcript/metadata rather than credentials or independent verification.
- **Temporary navigation vs. session state:** The Workspace picker streams local directories in bounded batches through Scandir (now using Scandir 0.2.0's bounded cache for completed listings) so folders can render before project-marker probes complete, while Elixir keeps filtering, deadlines, catalog counts, and worker admission. A browser disconnect stops demand, not an already-blocked syscall, so Workspace reserves dirty-I/O capacity and bounds admitted workers.
- **Optional projections vs. session transitions:** `hiweb` adds startup-loaded extension routes and slots, with optional `turn_metrics` and local `analytics` packages (session indices and CSP-compatible Vega-Lite views) that can be removed without affecting core sessions. Inbox and Workspace also share more session presentation and filtering.

After publication, replace this paragraph with the verified live article ("A coding-agent session should outlive its window"), `hiness` 0.6.0 on Hex, HexDocs, and the signed GitLab/GitHub release links. Do not post prospective URLs before they are observed live.

Background reading already live:
- Native directory cursor design: https://www.lukasrieder.com/blog/scandir-directory-scanning-in-elixir/
- macOS permission boundary: https://www.lukasrieder.com/blog/h-subagent-status-and-macos-permissions/

I would especially welcome feedback on two OTP design trade-offs: keeping startup-loaded LiveView extensions strictly read-only projections rather than runtime plugins, and bounding dirty-I/O scans whose underlying OS syscall cannot be cancelled when a client disconnects.

## Publication checks

- [ ] Replace the publication paragraph with the live article URL plus observed `hiness` 0.6.0, HexDocs, GitLab and GitHub links.
- [ ] Confirm the dependency snippet from a clean consumer (`{:harness, "~> 0.6.0", hex: :hiness}`).
- [ ] Confirm the published article and release notes match every claim at the final tag SHA.
- [ ] Obtain separate human approval for this exact forum post.
