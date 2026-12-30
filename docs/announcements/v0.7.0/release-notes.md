# H 0.7.0

> **Historical candidate notes.** The rollout instructions below describe the
> preparation stage. The [shared release ledger](../../../websites/shared/data/releases.yml)
> records publication on December 21, 2026. See the [release-record index](../README.md)
> for later releases.

Draft for publication after verification. Base release: `v0.6.0`; source scope: `git log --no-merges v0.6.0..HEAD` on the release candidate.

## Models stay current between app updates

H starts with LLMDB 2026.12.3 and a bundled fallback, including GPT‑6.3 Astra for the OpenAI API and Codex. The daemon checks supported providers’ model listings at boot and every 30 minutes. It keeps the last successful listing for offline use. Reopen a model picker to see additions; neither your default nor an existing session’s selected model changes.

Discovery covers OpenAI API, Anthropic, Gemini Developer API, OpenRouter, and Codex. It adds compatible models on existing transports; it does not add new transports, check your inference access, or guarantee a listed model supports every feature. You can set model metadata and disable discovery globally or per provider in [`models.json`](../../providers.md#model-discovery-and-local-overrides). This applies once your daemon runs 0.7.0; earlier builds do not gain discovery by themselves.

## Session and web improvements

- Inbox shows individual branches, and opening a session without a branch specified resumes the latest branch by committed activity. Existing branch links and already-open conversations stay on their selected branch. Older stores are indexed in the background without rewriting conversation history.
- `/name` updates the shared session title from any branch, in the web and terminal clients.
- Coding tool specs now prompt agents to pass the root of an independent subproject or worktree as `cwd` on each call, so that work does not unnecessarily wait on the session root. The lease rules are unchanged; overlapping work should still use the same root.
- The web client keeps the copy control visible while scrolling through a long code block and anchors path suggestions to their input.

## Dependency updates

ReqLLM is updated to 1.33.0 and Mint to 1.12.1, including a TLS certificate-validation fix. See the [dependency audit](../../dependency-audit.md) for updated lockfiles and audit scope. The daemon still owns inference retry policy.

## Rollout

Preserve the previous version’s download paths until the new artifacts are verified. The pre-tag site deploy points the existing macOS download examples and their checksums at `v0.6.0`; it does not advance the public release record. Expected native artifacts are the three Linux/macOS bundles, Apple Silicon DMG and Sparkle ZIP, versioned and stable `h_setup` archives, signed checksums and manifest, and `appcast.xml`. Publish the core `hiness` package on Hex only after signed native artifact and upgrade verification; publishing the optional `h_setup` Hex package is separate. Follow the [release procedure](../../releasing.md) for approval, signing, mirror verification and site promotion.
