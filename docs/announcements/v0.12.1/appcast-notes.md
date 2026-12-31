# H 0.12.1

- Fix derived `prompt_cache_key` length from 69 bytes to 53 bytes (`h-v1-` plus 48 hex chars) so OpenAI, managed Codex and OpenRouter requests stay within OpenAI's 64-character limit.
- Includes all 0.12.0 changes: subagent model and thinking choices, conversation-cumulative web usage estimates and provider-reported costs, image- and tool-argument-aware compaction sizing, new-session composer and Agent settings harness controls, and archived branch navigation.
- Update HexDocs overview metadata and tag links for 0.12.1.

Back up the data directory and finish active work before upgrading.
