# H v0.10.0

## Web workbench and history

- Inspect expandable compaction summaries in the transcript, with copy and fork controls.
- Expanded tool activity stays open as streaming output becomes committed history. Opening activity or compaction details pauses transcript following while you read.
- Workbench scrolling is contained within its panes; sidebar token counts use shorter labels.
- Image read results preserve their recorded MIME type during provider-history replay, including Gemini-to-Codex switching. This is covered by request-encoding tests, not a live-provider recovery guarantee.

## Development and internals

- `mix hiweb.dev --attach` runs a separate, asset-watching development UI against an existing daemon and loads configured, trusted extension UI without starting extension services. Actions still affect real sessions; it is not a sandbox.
- Centralized schema casting and serialization preserve explicit false/null fields and redact credential wrappers. Internal source integrations may need updates for normalized inputs and named mode atoms; no on-disk format migration is introduced.
