# H 0.12.0

- Choose a model and thinking setting for a **new** subagent, or list tool-capable model choices with `subagent` mode `models`. Existing children retain their settings; catalog prices are guidance, not a quality rating or a bill.
- Inspect conversation-cumulative cost estimates, provider-reported costs, cache use and missing usage coverage in the web session details. Figures are not a current-run bill or a spending guarantee.
- Automatic compaction includes images and tool arguments in sizing and reports when an oversized request cannot be cut usefully before calling a model.
- In the composer, the attachment button stays leftmost, followed by a harness selector for an empty new session or its fixed name thereafter. Agent settings offers the same selector, disabled once work has begun. Find archived branches in session navigation and see child model/thinking on subagent cards.
- Supported OpenAI, managed Codex and OpenRouter requests use opaque per-conversation cache identity where applicable; cache hits and savings are not guaranteed.

Back up the data directory and finish active work before upgrading.
