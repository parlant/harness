# H 0.12.1 — Fix OpenAI cache key length and web polish

**Candidate notes, not a published release.** Patch release on top of 0.12.0;
downloads, Hex, signed H.app and websites must not be described as published
until independently verified. See [the release procedure](../../releasing.md).

## Fix derived `prompt_cache_key` length

In 0.12.0, H derived opaque per-conversation cache keys as `"h-v1-"` plus the
full 64-character lowercase SHA-256 hex digest (69 bytes total), which exceeded
OpenAI's 64-character maximum for `prompt_cache_key` and failed requests with
HTTP 400.

0.12.1 truncates the SHA-256 digest to 24 bytes (48 lowercase hex characters),
producing a 53-byte opaque key (`h-v1-<48 hex chars>`) for supported OpenAI,
managed Codex and OpenRouter requests. Tests now assert `byte_size(key) <= 64`
across all three transports.

## Web workbench fixes

- **Composer harness selector styling**: Replaced the heavy bordered `.select`
  box in the new-session composer with a borderless `.composer-harness-select`
  control and chevron that matches the adjacent attachment and model controls.
- **Draft persistence across restarts**: `ComposerDraft` now persists unsent
  drafts across LiveView disconnects/reconnects and H.app restarts, reopens the
  reply composer when a saved draft is restored, and resynchronizes the draft
  text to the server via `pushEvent("composer_change", ...)`.
- **`subagent` `mode=models` rendering**: Model-listing calls (`mode: "models"`)
  and their results now render inside regular tool activity instead of creating
  empty subagent cards.

## Documentation and websites

- Updated `docs/hexdocs.md` so the HexDocs overview targets 0.12.1 and links to
  the `v0.12.1` tag.
- Added a **Code Mode** card (`House of Farnese` / `code_mode`) to the home-page
  harness profiles grid on `hiness.dev`, linking to a new user-facing
  `/features/code-mode/` page included in `llms.txt` and `llms-full.txt`, and
  refreshed feature, manual, and `H.app` site copy.

## Upgrade

Includes all 0.12.0 changes (subagent model choices, conversation-cumulative
usage and coverage details, image- and tool-argument-aware compaction sizing
with pre-dispatch uncompactable failure, new-session harness controls, and
archived branch navigation). Back up the data directory and let active work
finish before upgrading.
