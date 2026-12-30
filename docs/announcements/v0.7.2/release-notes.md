# H v0.7.2 — patch release candidate

> **Historical candidate notes.** The gates below describe preparation, not
> outstanding publication tasks. The [shared release ledger](../../../websites/shared/data/releases.yml)
> records publication on December 22, 2026. See the [release-record index](../README.md).

Base: v0.7.0. The v0.7.1 tag did not publish a release: its macOS bundle failed before signing, and the pipeline was canceled. Scope: H.app update-dialog release notes, web workbench presentation/copy fixes, queued manual compaction, simpler extension examples, daemon network bind preflight, and a Plug security patch. The compaction command now persists a waiting task and schedules it before follow-up inputs; provider transport and session-history formats are unchanged.

- The Sparkle update dialog includes this version's changelog rather than only a link to the release page. Future appcast generation fails if neither version-specific notes nor a published ledger entry with highlights exists. This does not retroactively alter the already published v0.7.0 appcast.
- Fix unreadable text and mismatched background colors in web transcript code blocks, including terminal-style blocks with sticky copy buttons.
- Add an inline-code copy suffix on hover or keyboard focus; leave it visible on touch devices. Clicking copies only the code fragment.
- Align the empty-session message with the Inbox folder header, including the compact view.
- Queue manual `/compact` requests while a conversation is busy, running them at a safe turn boundary before follow-up inputs instead of returning `conversation_busy`. Use `when_busy: "reject"` to retain the old behavior. Requests remain idempotent and can survive a coordinator restart; a redundant request behind automatic compaction settles without sending another summary request.
- Add short, linked recipes for configuring a compatible provider, adding a tool to a Coding-derived harness, and building a standalone harness profile. Profiles select instructions and tools, not a new inference transport or session engine.
- Fail startup configuration validation when a configured IPv4 bind address is unavailable, before draining an existing daemon during an upgrade. Check `network.json` and restore the interface or remove the address before retrying. This is an availability probe, not a full boot rehearsal.
- Update Plug from 1.20.6 to 1.21.0 throughout the core, web, and bundled extension lockfiles to fix the published local temporary-upload file permissions advisory (EEF-CVE-2026-155471). Hex audits pass. The v0.7.1 bundle failed because the extension lockfiles still resolved the old Plug version.

Do not promote the public website version until signed artifacts, both mirrors, and the Sparkle upgrade have been verified. See `docs/releasing.md` for the release gate and approval steps.
