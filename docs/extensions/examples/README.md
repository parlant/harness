# Extend H: three starting points

Pick the smallest change that fits your goal. These are **existing** extension boundaries, not a way to replace H's session engine.

1. [Add an OpenAI-compatible provider](provider.md) — a JSON catalog, no code or extension package.
2. [Add a tool to a Coding-derived harness](coding-tool.md) — keep Coding's instructions and tools, add one safe read-only tool under a *new* profile ID.
3. [Build your own harness profile](custom-harness.md) — choose your own instructions and toolset. H still owns history, scheduling, and recovery.

To add a sidebar item or LiveView instead, see [client extensions](../clients.md). To implement a different inference transport or agent runtime, the profile API is **not** a provider-registration/agent-loop replacement; see [provider boundaries](../providers.md) and [external integrations](../external-integrations.md). All BEAM extensions are trusted local code running with daemon authority, not a sandbox.
