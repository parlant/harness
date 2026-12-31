# H 0.12.0 — Subagent model choices and clearer usage accounting

**Candidate notes, not a published release.** Changes since 0.11.0 at the source
candidate; downloads, Hex, signed H.app and websites must not be described as
published until independently verified. See [the release procedure](../../releasing.md).

## Choose a model for a new subagent

The direct `subagent` tool can list tool-capable `provider:model` choices with an
optional query (`mode=models`) and accept explicit `model` and `thinking` values
for a new child. Available catalog prices and reasoning/context indicators are
shown as guidance, not quality benchmarks or quotes. By default, new children
inherit the parent's model and thinking setting. Existing children cannot be
reconfigured by a follow-up call. H does not automatically downgrade models or
promise a lower cost. Subagent cards in the web workbench show the child's model
and thinking setting.

## Inspect cumulative usage

Web session details now separate model-priced estimates from provider-reported
USD costs and show cache-token and usage coverage, including attempts whose
usage cannot be reconciled. The totals are conversation-cumulative, **not the
current run's bill or a hard spending limit**. Historical records may lack price,
cache or provider usage information. An estimate is not a provider charge.

Supported OpenAI, managed Codex and OpenRouter requests receive a stable,
opaque per-conversation cache identity without sending local session IDs.
Google is not assigned a synthetic identity. These options can help provider
routing/cache reuse where supported; they cannot guarantee cache hits or
savings and do not persist a provider cache key in the session store.

## More deliberate context handling

Automatic compaction sizing now accounts for images and tool arguments. It
requires a useful cut when a request is estimated to exceed its context budget.
If the request cannot be compacted usefully, generation stops with guidance
**before provider dispatch** instead of repeatedly summarizing or sending the
oversized request. Sizing remains an estimate, not the provider's tokenizer.

## Web and maintenance

- An empty new session can change harness before its first message without
  discarding the draft. The attachment button stays leftmost in the composer;
  the harness selector follows it while configurable and becomes a text label
  once fixed. Agent settings shows the same selector, disabled once the session
  is no longer configurable. Nonempty sessions cannot change harness this way.
- Archived branches remain accessible from web session navigation.
- Test synchronization and Rust Clippy maintenance improve the release checks.

## Compatibility and upgrade

The direct subagent tool schema adds a `models` mode and new-spawn options;
clients with copied/strict schemas should refresh them. The new
pre-dispatch compaction failure is a deliberate behavior change for
uncompactable oversized requests. Usage records add coverage fields; older
history cannot be retrospectively made complete. No new storage or transport
dependency is introduced by this candidate.

Back up the data directory and let active work finish before upgrading. Native
bundle builds, signatures, notarization, macOS upgrade checks, Hex publication
and website promotion require separate release-gate evidence; this candidate
note does not assert any of those have passed.
