# H v0.7.1 — patch release candidate

Base: v0.7.0. Scope: H.app update-dialog release notes, web workbench presentation/copy fixes, and daemon network bind preflight. No domain storage or provider behavior changes are intended.

- The Sparkle update dialog includes this version's changelog rather than only a link to the release page. Future appcast generation fails if neither version-specific notes nor a published ledger entry with highlights exists. This does not retroactively alter the already published v0.7.0 appcast.
- Fix unreadable text and mismatched background colors in web transcript code blocks, including terminal-style blocks with sticky copy buttons.
- Add an inline-code copy suffix on hover or keyboard focus; leave it visible on touch devices. Clicking copies only the code fragment.
- Align the empty-session message with the Inbox folder header, including the compact view.
- Fail startup configuration validation when a configured IPv4 bind address is unavailable, before draining an existing daemon during an upgrade. Check `network.json` and restore the interface or remove the address before retrying. This is an availability probe, not a full boot rehearsal.

Do not promote the public website version until signed artifacts, both mirrors, and the Sparkle upgrade have been verified. See `docs/releasing.md` for the release gate and approval steps.
