# H v0.9.0

## Session history and forks

- Gemini tool-call history restores saved thought signatures when the recorded model and call still match. This preserves more of the original request history; it is not a guarantee that a previously failing provider response will recover.
- Forking a compacted conversation into a new session now translates its compaction boundary to the copied entry IDs. Older new-session forks are not rewritten.
