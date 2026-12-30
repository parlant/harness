# Providers: stock accounts and MultiCodex

[Extensions index](../extensions.md) · [Stock account setup](../providers.md#managed-device-login) · [Install MultiCodex](../../extensions/multicodex/README.md)

## Implemented: credentials in core, policy in the extension

- [`H.Accounts`](../../lib/h/accounts.ex) owns configured aliases, login, refresh
  and private files. Stock uses one active alias. `/account` is an explicit
  persisted selection for future requests in that daemon; no core fallback to another
  stored alias or manual token. `/login` creates a missing alias; only the first alias is selected implicitly. `/logout [source]` removes the alias and its local credential, not the provider-side authorization.
- `H.Accounts` also owns [write-only API-key profiles](../providers.md#api-keys-for-a-background-daemon)
  for providers that use API keys instead of Codex OAuth. These profiles do
  not participate in MultiCodex selection.
- The [Codex auth client](../../lib/h/accounts/codex.ex) speaks the first-party
  device HTTP protocol used by [upstream Codex](https://github.com/openai/codex/blob/ac784eb10e6d02486b00d383b64822b69473c0e8/codex-rs/login/src/device_code_auth.rs).
  It does not read a Codex or Pi auth store. A token returned directly by the
  fixed TLS endpoint provides routing metadata, not proof of an H login identity.
  The device and usage endpoints are first-party compatibility surfaces, not a
  published third-party OAuth contract. Keep this opt-in and local-only.
- [`H.Accounts.Vault`](../../lib/h/accounts/vault.ex) is a single-writer store
  under the daemon's data-dir lock. Before a refresh consumes a rotating grant,
  H stores a reauthentication marker. An interrupted refresh or an ambiguous
  grant result requires a new login; it doesn't authorize replay. The private
  files are separate from session/catalog storage and not a same-UID security
  boundary.
- [MultiCodex](../../extensions/multicodex/README.md) is a path-loaded package.
  It owns the quota/spend parsing, polling cadence, cache and ordering. It uses
  the context's normal credential resolver in a background worker for usage
  requests. No polling in stock mode or on an owner's discovery read.

## Narrow adapter contract

The package contributes `codex_account_policy: %{module: mod, sources: aliases}`
through `H.Extension.configure/2`. Only one contribution is allowed. Its two
or more aliases can be configured before login. Boot does not require those
aliases or credentials to exist yet; only eligible signed-in aliases can be
selected. A pool with no signed-in eligible alias returns an availability error;
temporary cached ineligibility can instead park a pre-dispatch wait as described
below. Neither case dispatches to a different credential chain. The module implements
[`H.Provider.AccountPolicy`](../../lib/h/provider/account_policy.ex):

| Callback | Inputs / authority |
|---|---|
| `order/2` | Canonical model ID and candidate aliases. Return a subset in preference order, using only cached data. No tools, transcript, transport options or token passed here. |
| `rejected/3` | Model, alias, and a sanitized `:invalid_token` or `:rate_limited` fact. May update eligibility. Cannot approve dispatch or reinterpret the failure. |
| `unavailable/2` *(optional)* | Model ID and candidate aliases. Returns a cached generic unavailability map (`code`, `message`, optional `summary` for model catalogs, optional `wait: boolean()`, `wait_title`, `wait_detail`, `resumes_at_ms`, and `recheck_after_ms`). Never performs provider I/O. |
| `status/1` *(optional)* | Configured aliases. Returns cached sanitized status notes (`status_note` for the provider and `sources: %{alias_id => status_note}`), optionally `allow_credits`. Must not expose credentials, account IDs, emails, or balances. |
| `set_allow_credits/1` *(optional)* | An explicit owner choice after core persists it in `accounts.json`. Updates the policy's runtime credit eligibility; not a dispatch or retry authorization. |

The read/dispatch callbacks run in provider workers or status/catalog reads;
`set_allow_credits/1` runs on the owner settings path after persistence. None
runs in a session storage commit. MultiCodex bounds calls to its supervised cache;
the callback interface itself does not impose a timeout or prevent I/O by trusted
code. A missing, invalid, or failing required policy does not fall through to stock or
ambient auth. When `order/2` returns `[]` before any dispatch is attempted and
`unavailable/2` returns `wait: true`, the adapter returns a generic recoverable
wait payload (`wait: %{topic: "account_policy:openai_codex", title: ..., detail: ..., resumes_at: ...}`).
The session coordinator parks the task as `sleeping` with `wake.reason == "wait"`
and `live.<kind>.wait`, subscribes to `{:wait_signal, topic}` on `H.PubSub`, arms a
bounded fallback timer, and wakes automatically when MultiCodex broadcasts
`{:wait_signal, "account_policy:openai_codex"}` or when the conversation switches
models. Because zero external dispatches occurred, recoverable waits never replay an
in-flight request; a VM crash during an active dispatch still settles as
`interrupted`. This is a trusted in-VM extension, not a sandbox. There is no
broad effect hook, provider-registration API, or extension-driven retry loop.

[`H.Provider.ReqLLM`](../../lib/h/provider/req_llm.ex) owns dispatch:

1. Walk the returned candidate list within a credential-resolution deadline.
   Skip a source only for typed local credential unavailability. The extension
   can filter on usage; core never observes balances to make this decision.
2. Send SSE to the existing Codex endpoint with one isolated token/account pair
   and no transport retries. Use portable instruction/text/image and ordinary
   tool history, not opaque reasoning, continuation IDs, or reusable WebSockets.
3. Retry at most once within the attempt, on a **different account**, only when
   the pinned transport identifies an explicit HTTP `401 invalid_token` before
   any inference output. Close the first stream before reporting the fact and
   asking for an alternate. A bare 401, quota/credit error, `429`, timeout,
   cancellation, transport loss, incomplete stream, or failure after output
   cannot trigger account fallback. A `429` reports unknown-scope rate limiting
   so the extension can discard stale usage observations for future requests,
   not rotate around a possible shared limit. Explicitly classified transient
   provider failures (timeouts, transient Finch/Mint transport errors, HTTP
   `408`/`5xx`, truncated/incomplete SSE streams without completion, and
   explicit transient SSE error codes like `server_error` / `overloaded` /
   `service_unavailable`) return a `retryable: true` error so
   `H.Session.Server.Generation` can park the task as `sleeping` and retry with
   exponential backoff without persisting partial assistant output or executing
   any tool calls.
4. [`H.Session.Server`](../../lib/h/session/server.ex) persists a versioned
   one-dispatch (stock) or two-dispatch (pool) budget and `on_loss: "interrupt"`
   policy before managed generation or compaction. Worker loss, clean close, or
   VM restart does not replay an in-flight dispatch, even after disabling the
   extension. Older daemons don't honor the checkpoint; settle work before a
   downgrade.

**Not implemented:** alternate-account dispatch after a quota rejection on the same request. That
requires a provider signal establishing both pre-acceptance and account-local
scope, not error text, absence of tokens, or a recently polled usage balance.
Cache ranking does not prove either fact. Use only identities authorized for
this use, and do not use a pool to bypass workspace/provider controls.

[Core account tests](../../test/h/accounts_test.exs),
[extension lifecycle tests](../../test/h/extensions_test.exs),
[MultiCodex tests](../../extensions/multicodex/test/multicodex_test.exs) and
[ReqLLM tests](../../test/h/provider_req_llm_test.exs) use path artifacts,
fixture usage and mocked auth/transport replies. Recovery fixtures check that
interrupted managed dispatches do not replay. These tests do not establish live
provider compatibility or exactly-once billing.
