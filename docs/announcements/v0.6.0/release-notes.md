# H 0.6.0 release notes draft

> **Historical release-copy draft.** The candidate statements and publication
> checklist below are preserved from preparation. The release was subsequently
> published; see the [package status](README.md) and [release-record index](../README.md).

**Proposed title:** Faster Workspace browsing, provider visibility, and optional hiweb analytics

H 0.6.0 makes the local Workspace picker useful sooner in large directories. It streams bounded directory batches through the source-built Scandir NIF, paints folders before project-marker enrichment finishes, and can reuse a short-lived completed listing from Scandir 0.2.0. H still owns admission, filtering, deadlines and metadata work in Elixir. A blocked native filesystem call remains uninterruptible until the OS returns it.

The web workbench now presents the stock model catalog alongside provider settings and model selection. OpenRouter Auto can report the routed model and usage cost, and validated OpenRouter reasoning details survive supported tool continuations. OpenRouter chooses the underlying model and provider. Reported model and cost fields come from OpenRouter, and missing costs remain unknown. Review the provider's privacy, retention, routing and spending controls before sending sensitive context.

This release also upgrades the browser session workflow and file review workbench, and adds a concrete web extension host. The bundle includes optional turn-metrics and analytics packages with local session indexing and CSP-compatible charts. Core session state remains independent of those views. Inbox and Workspace filtering share more of the session UI, and Workspace can preview supported local media.

## Highlights

- Stream local Workspace folders in bounded batches and render the first useful rows before metadata enrichment completes.
- Use Scandir 0.2.0's short-lived, bounded listing cache for repeated local scans while H retains scan policy and capacity limits.
- Reworked `/settings/accounts` into a two-pane tabbed view (Model catalogue with official local provider logos, structured API-key profiles, and Codex device accounts) and added a live daemon-wide **Allow Codex workspace credits** switch both there and inside the Agent settings / New session dialogs.
- Select OpenRouter Auto explicitly, retain validated reasoning details across supported tool turns, and record valid provider-reported model and charge metadata.
- Load optional hiweb extension routes and slots at startup; bundle turn metrics and local multi-source analytics views.
- Filter Inbox sessions by working directory, tag or text, start a new session directly from a filtered empty existing folder, and reuse the same session presentation in Workspace.
- Use a shared vertical-tabbed Agent settings dialog (Provider → Model → Thinking, Approvals, Run budget, and conditional existing `AGENTS.md` editing) for both session creation and session configuration.
- Open the full file review browser directly on the Files tree (with Git changes and History one click away), toggle line wrapping (on by default), view safe Markdown through a compile-time `FilePane` representation registry, page oversized working-tree UTF-8 files in 64 KiB read-only chunks, and open `workspace:` links or `/review <file>` beside the conversation.
- Faster session loading & explicit navigation feedback: warm `LLMDB` asynchronously on daemon boot, stop accumulating historical revisions of latest-only conversation documents (`live`, `inbox`, `usage`, `summary`) in snapshots, skip redundant catalog/model fetches during disconnected LiveView mount, and show a delayed app-wide loading bar during slower navigations.
- Built-in `bash` tool now sanitizes console output by default (stripping ANSI colors, escape sequences, control characters, and carriage-return progress redraws to save tokens), with `sanitize: false` to opt into raw output.
- Running context summaries (`summary` conversation document): automatically maintained alongside commits, always shown in the Session details sidebar, and auto-displayed (with show/hide toggle) in the chat view whenever the latest 50-entry window contains only tool activity.
- Normalize recognized transient Finch/Mint transport failures into H's persisted provider retry path.

## Upgrade and compatibility notes

- `hiness` is the Hex package name; the OTP application and configuration key remain `:harness`.
- Scandir builds from source on supported Linux and macOS targets. Source consumers need Rust/Cargo and a native linker. Signed native H bundles include the compiled library.
- Web and analytics extension packages are optional, startup-loaded artifacts. They do not add a generic runtime plugin workflow to the core.
- OpenRouter Auto has variable routing, model capabilities, context limits and billing. Provider-reported metadata is not independent verification.
- H's host environment executes tools with the OS user's permissions. An interrupted unsafe effect is recorded rather than replayed automatically.

## Publication-only links

Add links only after verification:

- [ ] Tag-specific signed downloads and checksums on GitLab.
- [ ] Mirrored tag and assets on GitHub.
- [ ] `hiness` 0.6.0 on Hex and the 0.6.0 HexDocs source links.
- [ ] Live synchronized release pages on hiness.dev and hiness.app.
- [ ] Approved personal article, then approved social posts.

Do not replace the tracked 0.5.3 public download record with this draft. The candidate source version alone does not prove that 0.6.0 artifacts exist.
