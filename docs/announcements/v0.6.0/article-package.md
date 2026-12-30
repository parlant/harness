---
kind: editorial-handoff
project: H
release: 0.6.0
status: awaiting-assets-and-human-approval
privacy: public-safe
source_checkout: ~/Work/Parlant/www.lukasrieder.com
source_checkout_policy: read-only
updated: 2026-11-30
---

# Personal article package for H 0.6.0

> **Historical editorial handoff (November 30, 2026).** Release publication does
> not establish that these assets, approvals or editorial gates were completed.
> The draft and checklist below remain a preparation record; see [package status](README.md).

This handoff follows the `www.lukasrieder.com` editorial and Show and tell contracts inspected on 2026-11-30. Stage the eventual draft in that repository's `_drafts/` with no publication date, `review_status: awaiting-human-review`, `tags: [show-and-tell, elixir, otp, rust, coding-agents, open-source]`, `series: show-and-tell`, and `privacy: public-safe`. Do not move it to `_posts/` until every publish-gate item passes and Lukas explicitly approves the rendered article.

## Editorial direction

**Working title:** A coding-agent session should outlive its window

**Description:** H 0.6.0 keeps durable work in the daemon while terminal and browser clients, progressive filesystem scans, and optional analytics each retain a deliberately smaller lifetime.

**Article focus:** Follow one session from the terminal into the browser. Use that workflow to explain three ownership boundaries: durable session transitions and provider retries, ephemeral Workspace navigation, and optional web projections. Scandir is one concrete example rather than the subject of the article; the existing Scandir article remains the implementation-depth link.

**Central trade-off:** Keeping clients replaceable makes session continuity possible, but it requires explicit answers for what survives a disconnect or VM restart. H persists replay policy before effects, does not treat supervision as durability, does not replay interrupted unsafe tools, and does not pretend a browser cancellation can interrupt a blocked filesystem syscall. The result is less magical than “everything resumes,” but its failure behavior is inspectable.

**Lukas's role:** Source history attributes the relevant H, Scandir, and article work to Lukas Rieder. Confirm first-person wording and any collaborator boundary with Lukas before the draft gate. Do not infer a sole-authorship claim beyond those source records.

Do not turn the article into a feature list, benchmark claim, or general claim that NIFs make filesystem work fast. No latency or throughput benchmark is confirmed. Keep provider behavior, filesystem cancellation, unsafe-effect replay, and extension boundaries qualified exactly as implemented.

## Full article draft

# A coding-agent session should outlive its window

A coding-agent run often starts in the place where the work is already happening: a terminal. The awkward moment comes later. The useful context is in that run, but the terminal window is no longer the useful place to watch it. Perhaps the next step is reviewing a long answer, checking files, or opening the same work from another machine-facing interface.

H treats that as one session viewed through different clients. A run started with the Rust terminal client can continue in the local daemon after the client closes. The browser workbench can then open the same session, read its committed history, and follow new entries. It is not reconnecting to a hidden terminal process. Both clients are looking at work owned elsewhere.

That distinction drives much of H 0.6.0. The release improves the browser workflow around provider selection, Workspace navigation, Inbox filtering, and optional analytics, but the more interesting design is what those features do *not* own. A browser owns navigation. A filesystem cursor owns a short scan. An analytics extension owns a projection. The daemon owns the session.

## Persist decisions, not windows

It is tempting to describe this as an OTP supervision feature. Supervision helps keep processes running, but restarting a process does not make its effects durable. If a model request or shell command was in flight, a new worker cannot safely infer whether the outside world observed it.

H therefore records domain transitions and replay policy separately from runtime workers. A recognized transient provider failure becomes a persisted sleeping task with a deadline; only then does the server arm a timer for the next attempt. Transport-level retries are disabled, so there is one place making the dispatch decision. After a restart, H can inspect the checkpoint rather than guessing what a client or HTTP library might already have retried.

The same rule becomes stricter around tools. A safe read can be attempted again from a recorded boundary. An interrupted `write`, `edit`, or `bash` operation is reported as interrupted instead of being replayed merely because an OTP worker restarted. This is not exactly-once execution, and H does not present it as such. It is an explicit choice to prefer a visible incomplete effect over a duplicated unsafe one.

Closing the terminal is much less dramatic than a VM failure. The terminal's subscriptions and rendering disappear, while the daemon's session owner and committed conversation remain. In the browser, the user sees the same session rather than a client-specific copy. H's Inbox and Workspace now reuse more of that session presentation, so moving from “which repository needs attention?” to “what is this run doing?” does not create another source of truth.

## A model picker is not an account vault

The provider UI follows the same separation. H 0.6.0 exposes a read-only stock model catalog independently of configured provider accounts. The browser can show known choices without making a provider request or treating the presence of a catalog row as proof that credentials exist.

Account aliases and keys belong to the account boundary. Session generation stores the selected route and the bounded state needed to continue it. For OpenRouter, that includes validated reasoning-detail objects when they are required across later tool turns. Those details are transcript data, not credentials: H limits their shape, count, and size, rejects credential-looking values, and does not send them to unrelated providers. When OpenRouter reports the routed model or a valid cost, H records that report while keeping the distinction between provider metadata and independent verification.

This adds some ceremony. The catalog, account service, session picker, and provider adapter cannot be collapsed into one convenient map. In return, opening a settings screen cannot silently become a provider call, and changing a configured account cannot retroactively change the dispatch policy of an attempt already under way.

## Navigation is intentionally temporary

The Workspace picker is where the lifetime boundary becomes visible on screen. Opening a directory with many project checkouts does not need to block the first useful rows on every project-marker and symlink probe. H asks Scandir for a bounded native batch, renders known folders, and performs filtering, catalog counts, metadata checks, and deadlines in Elixir. A user can enter one of those folders while enrichment of its siblings is still finishing.

The cursor is not session state. Neither the cursor nor the browser request identity is written to durable storage. If navigation moves to another folder, H retains the previous view until the new directory opens, then drops late frames from the old request. Returning to a parent may reuse Scandir 0.2.0's bounded, short-lived cache, but only if the earlier listing reached the end within the cache's entry limit. The cache is an optimization, never the authoritative Workspace catalog.

This is deliberately narrower than making all filesystem access incremental. Snapshot browsing, recursive discovery, review, and coding tools keep their existing protocols. The [earlier Scandir article](https://www.lukasrieder.com/blog/scandir-directory-scanning-in-elixir/) covers why a native directory cursor is different from wrapping `File.ls/1` in a lazy Elixir stream. In H, the important addition is ownership: the NIF advances `opendir`/`readdir`/`closedir`; Elixir decides whether another batch should be requested at all.

Cancellation also has an honest limit. Once a filesystem call is blocked in the operating system, a browser disconnect cannot interrupt that syscall. H stops demand, admits only a bounded number of Workspace workers, and leaves dirty-I/O capacity outside that allowance, but the worker keeps its slot until the call returns and cleanup completes. A port or separate OS process would provide a stronger crash and blocking boundary at the cost of another protocol and process lifecycle. H 0.6.0 keeps the smaller in-VM boundary and documents what it cannot guarantee. The same concern appears at the macOS permission boundary, discussed in the [H status and permissions article](https://www.lukasrieder.com/blog/h-subagent-status-and-macos-permissions/): process ownership and operating-system access are related, but they are not interchangeable.

## Optional views should remain optional

The browser can now load concrete web extension routes and slots at startup. The release bundle includes turn metrics and local analytics views, including session indices and CSP-compatible charts. These are useful after moving a run from the terminal to the browser, but they do not become participants in the session state machine.

An extension reads committed session data and builds a projection. Removing it removes the view, not the conversation. The web shell offers explicit slots rather than a generic runtime plugin system, and the extension packages are loaded at startup rather than mutating a running session. That limits flexibility, but it also keeps a chart or indexer from acquiring accidental ownership of retries, work leases, or conversation transitions.

## One workflow, several lifetimes

H 0.6.0 does not make every operation resumable. It makes the boundaries more useful and more visible. Durable session work can outlive a terminal window. Provider retries can survive because their intent and deadline were recorded before a timer became responsible for them. Unsafe interrupted effects stay interrupted. Workspace scans remain disposable and bounded. Analytics remain rebuildable views.

That is the trade-off behind the workflow: continuity comes less from keeping every process alive than from deciding which facts deserve to survive. Once those lifetimes are separate, closing a terminal and opening a browser is no longer a handoff between two competing owners. It is simply another view onto the same run.

## Draft fact and style review

- Recheck every implementation claim against the approved tag SHA and replace source references with tag-specific links where the final article needs them.
- Confirm the article remains within 900–1,500 words after editorial additions; the draft above is approximately 1,220 words.
- Run the editorial unslop/read-aloud pass after inserting approved assets, without changing the qualified failure and privacy claims.

## Confirmed evidence

| Claim | Source |
| --- | --- |
| Terminal and browser clients share daemon-owned sessions; supervision is not durability, provider retries persist sleeping tasks/deadlines before arming timers, and unsafe interrupted tools are not replayed. | `docs/architecture.md`, `lib/h/session/server/generation.ex`, `test/h/tool_crash_recovery_test.exs`, `test/h/vm_restart_test.exs`, commit `9e0a850` |
| The stock model catalog is read-only and separate from configured accounts; OpenRouter Auto retains bounded validated `reasoning_details` across tool turns and records provider-reported model/cost fields. | `docs/architecture.md`, `docs/providers.md`, commits `78216aa`, `5f54502`, `1ef5333`, `4912ee1`, `5e4933d` |
| H's progressive Workspace picker owns policy in Elixir, uses a bounded native cursor via Scandir 0.2.0's cache path, paints initial rows before enrichment, and shares Inbox session UI. | `docs/architecture.md`, `lib/h/daemon/workspace_scan.ex`, `clients/web/lib/h_web/live/workspace_live.ex`, commits `caaff0c`, `6068534` |
| A native filesystem call cannot be cancelled by disconnecting the consumer; Workspace limits admitted workers and reserves dirty-I/O capacity. | `docs/architecture.md` Progressive Workspace picker section |
| Startup-loaded `hiweb` extension routes and slots host optional `turn_metrics` and `analytics` packages without participating in core session transitions. | `docs/architecture.md`, commits `2f84e99`, `95a1fa1`, `ff2a944` |
| Existing related Scandir implementation article is live. | https://www.lukasrieder.com/blog/scandir-directory-scanning-in-elixir/ checked 2026-11-30 |
| Existing H/macOS boundary article is live. | https://www.lukasrieder.com/blog/h-subagent-status-and-macos-permissions/ checked 2026-11-30 |

Candidate facts must be rechecked at the approved tag SHA. The eventual article should cite a tag-specific source URL, not `main`, for release-specific behavior.

## Required assets and approvals

These blockers keep the package out of `_drafts/` under the editorial Draft gate or out of publication under the Publish gate:

- [ ] Lukas supplies or approves the concrete inciting incident and his motivation for this workflow design. Repository evidence cannot invent his memory or motivation.
- [ ] Lukas confirms his contribution and any collaborator boundaries.
- [ ] Supply and review sanitized firsthand desktop/mobile screenshots of the H 0.6.0 workflow (for example Workspace/Inbox or session continuation), store them under `assets/images/posts/<approved-slug>/`, record dimensions, and obtain ownership/publication approval.
- [ ] Obtain one exact testimonial, the speaker's publishable name, role and organization, source pointer, any approved edits, and explicit publication permission/date. Do not turn feedback into a quote.
- [ ] Select a stable demonstration video or interview with publication permission and captions/transcript. None was confirmed during this preparation.
- [ ] Confirm the two live internal depth links have distinct reader purposes: the Scandir article for the native directory cursor design and the H/macOS article for operating-system permission boundaries.
- [ ] Confirm the canonical project destination and live 0.6.0 release URL after publication.
- [ ] Run the personal site's `make verify` against the staged article and assets. Because this package does not alter that checkout, no personal-site content check was run here.
- [ ] Lukas reviews the complete rendered article and explicitly approves publication.

## Publish-gate snapshot

| Contract item | Status | Evidence or next action |
| --- | --- | --- |
| Positioning | BLOCKED | Confirm Lukas's spoken explanation and intended reader. |
| Origin | BLOCKED | Inciting incident and motivation require Lukas's account. |
| Contribution | BLOCKED | Confirm role and collaborator boundary. |
| Benefits | PASS for observable behavior | Terminal-to-browser continuity, first-batch Workspace navigation, separated provider catalog and optional views; no speed claims. |
| Use case | PASS for source-backed flow | Terminal session continuing in browser, Workspace navigation, and optional analytics are covered by source/tests; confirm with Lukas. |
| Project link | BLOCKED | Use hiness.dev plus the verified tag/release URL after publication. |
| Screenshot | BLOCKED | Supply sanitized desktop/mobile screenshots, dimension, and approve. |
| Testimonial | BLOCKED | Obtain exact approved quote and attribution. |
| Video or interview | BLOCKED | Select a permitted captioned/transcribed recording. |
| Horizontal path | PASS in plan | Use `series: show-and-tell` and `show-and-tell` tag. |
| Vertical paths | PASS for live targets, review intent | Scandir (native cursor) and H/macOS (OS permissions) are live; confirm distinct editorial intent. |
| Privacy | PASS for current source facts | Recheck screenshots and quote separately. |
| Source quality | PASS for candidate draft | Recheck all facts and public URLs at the approved tag SHA. |
| Prose | DRAFT READY | Full ~1,220-word draft written; run unslop/read-aloud pass after adding approved assets. |
| Human review | BLOCKED | Explicit final rendered approval required. |
| Site verification | BLOCKED | Run after staging in the editorial repository. |

## Handoff order

1. Complete the missing interview and media approvals one question at a time under the Show and tell skill.
2. Recheck source facts against the approved 0.6.0 tag and verify all publication URLs.
3. Write `_drafts/<approved-slug>.md`; add focused verification only for structural behavior, metadata and links, not incidental prose.
4. Preview with drafts, run `make verify`, perform the unslop/read-aloud review, and collect final approval.
5. Publish and verify the live canonical page and social preview.
6. Only then insert the article URL into the separately approved LinkedIn and ElixirForum drafts.

## Additional integrated 0.6.0 workbench scope (pre-tag candidate)

The integrated 0.6.0 release candidate also includes:
- Filtered empty existing Inbox folder creation (`+ New`) sharing the same workspace-group flow.
- A shared vertical-tabbed Agent settings dialog (`HWeb.AgentSettingsComponents`) across Inbox/Workspace session creation and `SessionLive` settings, with Provider → Model → Thinking selection, optional Approvals/Run budget tabs, and a conditional existing `AGENTS.md` tab backed by revision-checked, lease-guarded `GET/POST /api/v1/workspaces/agents`.
- Upgraded file review (`HWeb.FilePane`): opens directly on the Files tree (with Git changes and History tabs), line wrap on by default with toggle, a compile-time representation registry with safe built-in Markdown preview, bounded 64 KiB read-only byte paging for oversized working-tree UTF-8 files across host and remote environments, and side-by-side read-only file review panes in conversations (`workspace:` Markdown links and `/review <file>`).
- Shared H mark icon on the `hiness.dev · CLI & Manual` footer link across both `hiness.dev` and `hiness.app`.
