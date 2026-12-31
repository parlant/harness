# H 0.12.1

- Fix derived `prompt_cache_key` length from 69 bytes to 53 bytes (`h-v1-` plus 48 hex chars) so OpenAI, managed Codex and OpenRouter requests stay within OpenAI's 64-character limit.
- Keep unsent web composer drafts across H.app restarts and LiveView reconnects, and style the new-session composer harness selector to match the rest of the composer bar.
- Render `subagent` `mode=models` calls as regular tool activity instead of subagent cards.
- Includes all 0.12.0 changes: subagent model and thinking choices, conversation-cumulative web usage estimates and provider-reported costs, image- and tool-argument-aware compaction sizing, new-session harness controls, and archived branch navigation.

Back up the data directory and finish active work before upgrading.
