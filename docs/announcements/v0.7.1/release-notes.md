# H v0.7.1 — patch release candidate

> **Historical, unpublished candidate.** The macOS bundle failed before signing
> and the pipeline was canceled, as recorded in the [0.7.2 handoff](../v0.7.2/release-notes.md).
> This is not a published release; see the [release-record index](../README.md).

Base: v0.7.0. Scope: H.app update-dialog release notes, web workbench presentation/copy fixes, daemon network bind preflight, and a Plug security patch. No domain storage or provider behavior changes are intended.

- The Sparkle update dialog includes this version's changelog rather than only a link to the release page. Future appcast generation fails if neither version-specific notes nor a published ledger entry with highlights exists. This does not retroactively alter the already published v0.7.0 appcast.
- Fix unreadable text and mismatched background colors in web transcript code blocks, including terminal-style blocks with sticky copy buttons.
- Add an inline-code copy suffix on hover or keyboard focus; leave it visible on touch devices. Clicking copies only the code fragment.
- Align the empty-session message with the Inbox folder header, including the compact view.
- Fail startup configuration validation when a configured IPv4 bind address is unavailable, before draining an existing daemon during an upgrade. Check `network.json` and restore the interface or remove the address before retrying. This is an availability probe, not a full boot rehearsal.
- Update Plug from 1.20.6 to 1.21.0 in the core and web lockfiles to fix the published local temporary-upload file permissions advisory (EEF-CVE-2026-155471). Both Hex audits now pass.

Do not promote the public website version until signed artifacts, both mirrors, and the Sparkle upgrade have been verified. See `docs/releasing.md` for the release gate and approval steps.
