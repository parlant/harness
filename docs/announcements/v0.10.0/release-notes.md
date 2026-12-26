# H v0.10.0

Changes since v0.9.0. Native downloads were published on December 25, 2026 on [GitLab](https://gitlab.com/parlant-co/harness/-/releases/v0.10.0) and [GitHub](https://github.com/parlant/harness/releases/tag/v0.10.0). The owner published [hiness 0.10.0 on Hex](https://hex.pm/packages/hiness/0.10.0), including [HexDocs](https://hiness.hexdocs.pm/0.10.0/overview.html), on December 26, 2026.

## Web workbench

- Compaction checkpoints now appear in the transcript with expandable summaries, copy, and fork controls. Opening a summary pauses transcript following while you read.
- Streaming activity keeps expanded tool groups open as they move into committed history, with steadier status alignment. Subagent cards no longer expose a duplicate parent-task abort control.
- The workbench contains scrolling within its panes using CSS instead of JavaScript keyboard-height overrides. Sidebar token counts use compact `k`/`m` labels.

## Develop against a running daemon

`mix hiweb.dev --attach` (alias `mix hweb.dev`) starts a separate development web UI against an existing daemon, without starting a second daemon or taking its store lock. It builds assets, owns their watchers, and loads enabled, trusted prebuilt extension UI without starting extension services. Node.js and installed asset dependencies are required; see the [web development guide](../../../clients/web/README.md).

This is **not a sandbox**: UI actions affect the attached daemon's real sessions. Loopback is the default. An explicit non-loopback bind exposes development facilities over unencrypted HTTP and is only suitable for a trusted private network. Extensions needing in-VM services require a compatible fallback; rebuilding the UI does not update the running engine or extension packages.

## History replay and data boundaries

- Image results from `read` retain their recorded MIME type when projected into provider history, including when switching from Gemini to Codex. Explicit `media_type` takes precedence over legacy `mime_type`. Coverage exercises request encoding with fixtures; no live-provider recovery is claimed.
- `H.Schema` centralizes declarative casting, field projection, and JSON serialization. Boundary readers preserve explicit `false` and `nil` values; credential wrappers are redacted during serialization and catalog error sanitization.
- Session-runtime bookkeeping uses dedicated structs and explicit mode atoms. **Source API compatibility:** internal helpers that accepted boolean modes now require named atoms (for example `H.Provider.Compatible.stage/4`), and domain helpers such as `H.Session.ContextSummary` expect normalized entries. Integrations calling these helpers directly should review the source changes rather than assume drop-in compatibility.

No dependency or on-disk format migration is introduced by this release. The research and feature-gap documents added in this range are design inputs, not shipped capabilities. Local fake-provider tests do not replace the signing, upgrade, platform, and publication gates in the [release procedure](../../releasing.md).
