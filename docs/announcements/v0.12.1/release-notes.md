# H 0.12.1 — Fix `prompt_cache_key` length for OpenAI requests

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

## Documentation

- Updated `docs/hexdocs.md` so the HexDocs overview targets 0.12.1 and links to
  the `v0.12.1` tag.

## Upgrade

Includes all 0.12.0 changes (subagent model choices, conversation-cumulative
usage and coverage details, image- and tool-argument-aware compaction sizing
with pre-dispatch uncompactable failure, new-session harness controls, and
archived branch navigation). Back up the data directory and let active work
finish before upgrading.
