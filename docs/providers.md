# Model providers

The daemon resolves provider credentials, not the browser or terminal client.
Use the daemon's write-only credential profiles for API keys or device login
for Codex. Environment credentials and private `providers.json` are also
available for manual setups. For Phoenix this is
`${H_DATA_DIR:-$HOME/.local/share/h}`; for `H.serve()` it is the `data_dir`
option or `~/.local/share/h`. Both clients use the same model catalog.

## Model discovery and local overrides

The standalone daemon starts with the packaged LLMDB snapshot and H's curated
fallback. In the background it checks the configured OpenAI API, Anthropic,
Google Gemini Developer API, OpenRouter, and OpenAI Codex model listings at boot
and every 30 minutes. OpenRouter and Codex are public metadata requests with no
credentials sent. H only uses a stock provider's active vault alias or
its dedicated environment key for the matching first-party endpoint. It never
sends explicit inference credentials from `provider_config`. These requests
list models; they do not call inference.

H adds compatible text models on transports it already supports; a listing is
not a guarantee of tool support, account access, pricing, or a new API protocol.
The packaged models remain available if a request fails. H keeps the last
successful provider listing in `provider-model-cache.json` in the daemon's data
directory, so offline startup doesn't need a provider request. Opening a model
picker again reads the current daemon catalogue. Discovery does not change any
session's selected model or the daemon's default. No H.app update is needed
when a listing adds a model compatible with an existing H adapter.

For local settings, copy the [example](../examples/providers/models.json) to
`<data_dir>/models.json` (normally `~/.local/share/h/models.json`). Use a regular
file that is not group- or world-writable. H checks for changes every minute;
use `h-daemon --no-extensions --check-config` to validate core configuration
without loading extensions. Without the bypass, `--check-config` also loads
enabled BEAM artifacts and invokes their trusted callbacks; see
[validation limits](extensions/daemon.md#trust-and-validation-limits). Invalid edits retain the last
settings that loaded successfully. The file supports:

- `"refresh": false` to disable discovery and hide cached models (the bundled
  fallback and local models stay available).
- `"disabled_providers": ["openrouter"]` to do that for specific providers.
- `"models"`: stock provider IDs mapped to objects keyed by exact model ID.
  Add a supported model or override individual fields. Fields are `name`,
  `context`, `output`, boolean `tools`, `reasoning` or `images`, and optional
  `input_price`, `output_price`, `cache_read_price`, `cache_write_price` in
  USD per million tokens. A flat price does not replace a bundled tiered or
  conditional rate. For Codex, `responses_lite` selects its Lite request format.
  For Anthropic, `thinking_types` can declare supported modes (`adaptive`,
  `enabled`, `disabled`, or `between_tools`). Set only metadata you have
  verified; do not put credentials here.

A model override cannot set a host, credentials, or an arbitrary request
format. For a different endpoint, use a named Chat Completions provider below.
Vertex, DeepSeek and named providers are not queried automatically; their local
configuration or bundled catalogue still works. Embedded hosts opt into
background discovery with `discover_models: true` or the matching `:harness`
application setting.

## API keys for a background daemon

A LaunchAgent does not inherit exports from your interactive shell. H does not
copy those exports into launchd or into its vault. In `hi` use
`/key set openai work` and paste the key into the **separate masked prompt**;
never put a key in a slash-command argument or a conversation message.
`/key list` shows provider and alias names only. To choose among saved aliases,
use `/key use openai work`. The first saved alias becomes active; later ones
are selected explicitly. Phoenix has the same controls in **Account settings**.

Supports API keys for `openai`, `anthropic`, `google` (Gemini Developer API),
`deepseek`, `openrouter`, and registered [named compatible providers](#named-openai-compatible-providers),
with up to eight aliases per provider. Codex
continues to use `/login`, and Vertex keeps its existing Express/ADC setup.
For stock API-key providers, the active stored key takes precedence over the
corresponding daemon environment variable; without a stored profile the environment
still works. Explicit server-side `credentials_opts[:api_key]` takes precedence
over both. Named providers use only their active vault alias.
The daemon resolves the key on the next request, so saving or switching does
not require a restart. If a run paused for missing credentials, use `/continue`
after setup. Presence of a key is not a provider-side validation check.

The vault is `<data_dir>/credentials/api-keys.json`, an owner-only, atomically
replaced file. Keys do not go into the transcript, account listings, the
LaunchAgent plist, or `accounts.json`. This is OS-user protection, not a
keychain or a sandbox for tools running as the same user. Revoke old keys in
the provider dashboard when rotating them.

## OpenRouter Auto

Save an OpenRouter key with `/key set openrouter <alias>` (or use
`OPENROUTER_API_KEY` in the daemon environment), then explicitly select
`openrouter:openrouter/auto` in `/model` or the web model picker. The ID after
`openrouter:` is OpenRouter's exact `openrouter/auto` ID. Adding a key or
listing Auto does not select it as a new default; set `default_model` explicitly
if desired. The catalog also lists other OpenRouter models and, where known,
stock model prices in USD per million tokens. These are catalog estimates, not
billing records.

Auto delegates the choice of model, reasoning, and underlying provider to
OpenRouter; those choices can change between requests. It is a general-purpose
router, not a coding-specialized model. H sends the model slug without an
Auto plugin configuration. Review guardrails, zero-data-retention (ZDR), and
provider restrictions on OpenRouter. H has no dedicated UI or API for the
per-request Auto plugin's allowed/excluded models or cost tier. See the
[OpenRouter Auto Router guide](https://openrouter.ai/docs/guides/routing/routers/auto-router.md).
Conversation context, tool definitions, tool results, and any attachments sent
in the request may reach OpenRouter and its selected providers. Review their
privacy, retention and routing policies before using it with sensitive data. H
does not pin or verify the selected provider, or guarantee any particular model,
capabilities, or account access.

The stream starts with the requested Auto ID. When OpenRouter returns a valid
model ID, H records it as `openrouter_returned_model` in provider metadata;
this is the model reported by OpenRouter, not independent verification of the
model or underlying provider. H requests usage in the stream and records token
counts when available and, when a valid charge is reported, the cost in USD as
reported usage rather than a catalog estimate. The reported cost is included in
cumulative usage. H does not expose other Auto routing response information.

Auto's catalog price is unknown (not free). If OpenRouter omits a charge or
returns an invalid one, H leaves the turn cost unknown rather than estimating
it from the requested or returned model. Cumulative usage treats missing costs
as zero and can therefore omit charges; `max_cost_usd` checks at turn boundaries
and cannot reliably limit unknown charges or spend within a turn. Check
OpenRouter's billing for actual spend and use provider-side spending limits. The
public catalog advertises a 2M context, but routed models can have smaller
limits; H does not use that number as a guaranteed context or output limit.
Automatic compaction falls back to H's generic threshold unless configured
separately. The current OpenRouter transport uses Finch's asynchronous stream;
it does not provide backpressure on the receiving worker's mailbox. A fast or
oversized provider response can consume substantial memory. Use provider-side
limits and treat the endpoint as trusted; this is not a bounded-stream guarantee.

## Named OpenAI-compatible providers

The daemon reads **`<data_dir>/openai-compatible.json` at startup**. This is an
optional, credential-free catalog. It is separate from `providers.json`,
`accounts.json`, and `extensions.json`; it also works with `--no-extensions`.
The daemon rejects malformed files instead of switching to another provider.

Start with the version-1 [example catalog](../examples/providers/openai-compatible.json)
and replace the example endpoint and models with your actual provider details. The `providers` object maps provider IDs to a `name`, HTTPS
`base_url` (include `/v1` if needed), and a `models` object keyed by exact model
IDs. The daemon appends `/chat/completions`. Provider IDs are lowercase ASCII
names (up to 32 characters, starting with a letter, with digits, `-` or `_`
allowed); stock IDs and their hyphen aliases are reserved. The file must be a
regular file and not group- or world-writable. Each listed model supports
Chat Completions SSE and tool calls. The declared output limit caps
`max_tokens`; `reasoning_effort` is sent only for models marked as supporting
it. Prices are USD per million tokens and are used for **estimated** usage
costs, not billing verification.

Models appear in `hi /model` and the daemon catalog even before a key is
stored. Saving a key does not change the default or the current conversation.
The canonical identity is `provider:model-id`, including the model ID's exact
case and any slashes. The daemon uses only the provider's active vault alias;
it ignores shell keys, `providers.json` credentials, and other providers'
keys. There is no alternate-account dispatch on failure or automatic replay after
worker/VM loss during a named-provider attempt. Explicitly classified transient
failures can still use the coordinator's bounded [provider retries](protocol.md#provider-retries);
transport retries are disabled. Use `/continue` to make a new attempt after a
terminal failure once the problem is fixed. Removing a provider makes its key
profiles inert **after restart**; it does not delete them. A release without named-provider support cannot open
an API-key vault containing named profiles; plan rollback before adding the
first named key. Use a new provider ID for a different service or
trust boundary rather than repointing an ID that has keys saved.

### Web settings

Open **Providers** (`/settings/providers`) from Workspaces, Inbox, or a
conversation. Owners can add a named endpoint or edit a saved provider's
name and model catalog. The form uses the exact model IDs as JSON object keys
and includes an example entry for new providers. The daemon validates the same
schema as at boot, rejects stale edits, and atomically writes the catalog for
the next restart. Removal is also staged for restart and does not erase saved
keys. No requests go to the provider when saving. An existing
provider ID cannot be repointed through the web editor; add a new ID for a
new endpoint. Stock endpoint configuration and MultiCodex are not edited here.

Use **Keys & accounts** to save or switch a write-only API key profile after
the provider is registered. In a conversation, **Provider** filters the model
list; only choosing a **Model** changes the session's stored model ID.

### Configure a named provider

1. Save your catalog to `~/.local/share/h/openai-compatible.json` (or the
   daemon's configured data directory). If the file already exists, merge
   your provider under `providers` rather than replacing other entries.
2. Validate core configuration with `h-daemon --data-dir "$HOME/.local/share/h" --no-extensions --check-config`,
   then restart the daemon normally when idle (the check's bypass does not change
   `extensions.json`). If upgrading the release, follow
   [local daemon management](hi/management.md#install-for-use-in-any-project).
3. In `hi`, run `/key set example-router default` with your actual provider ID
   and paste the key into the **masked prompt**. Then select the model with
   `/model`, for example `example-router:vendor/Example-Vision`. If another
   alias is already active, choose explicitly with `/key use example-router default`.

Do not put the key in the command line, the catalog, or the transcript. No
restart is needed for key changes. The daemon host must be able to reach the
configured HTTPS endpoint and trust its TLS certificate.

## H-owned settings

`providers.json` must be a regular file (not a symlink) with no group or other
access, for example mode `0600`. H reads it on demand and does not write it.
The file is optional; omit sections and fields you don't use. Unlike the named
provider catalog, an unreadable, insecure, malformed or wrong-version file is
currently treated as absent settings, not a boot error. Do not rely on it to
force a particular credential or default model when validation fails.

```json
{
  "version": 1,
  "default_model": "openai_codex:gpt-6.1-sol",
  "openai_codex": {
    "access_token": "REPLACE_WITH_OAUTH_ACCESS_TOKEN",
    "account_id": "REPLACE_WITH_ACCOUNT_ID",
    "expires_at_ms": 0,
    "transport": "sse"
  },
  "google_vertex": {
    "project_id": "your-gcp-project",
    "location": "global"
  }
}
```

Set `expires_at_ms` to the real Unix expiry in milliseconds; `0` is already
expired. For Vertex Express Mode, use `"google_vertex": {"api_key": "..."}`
in place of the project and location. Environment credentials and explicit
provider options can override the file. Keep it out of Git.

## OpenAI Codex

Codex uses ChatGPT OAuth, not `OPENAI_API_KEY` or the OpenAI API credit
balance. Use managed device login on a local daemon, or provision a current
access token manually.

The offline picker includes `openai_codex:gpt-6.2-sol`,
`openai_codex:gpt-6.2-astra` and `openai_codex:gpt-6.3-astra`. They use Codex
Responses Lite and the Codex default context windows (500,000, 272,000, and
272,000 tokens), not the limits of the `openai:` API models. The public Codex
model listing can add newer models without changing the app. It does not
verify access for a specific ChatGPT account or workspace.

### Managed device login

With a running daemon, use `hi login` without a session, `/login` in a session,
or **Account settings** in Phoenix. On a fresh daemon, choose “Set up Codex
device login” in the UI or run `hi login` directly. The daemon creates
`accounts.json` with an alias named `default`; it does not need a restart. To
choose a different first alias or add another one and sign in, run
`hi login openai_codex work` (inside a session: `/login openai_codex work`).
`openai-codex` is also accepted. Enable device-code login in your ChatGPT
security settings or ask your workspace administrator. Use `/model` to select
a Codex model; login does not change the conversation's model.

`hi account list`, `hi account add work`, and `hi account use work` also work
without a session. Inside a session use `/account`, `/account add work`, or
`/account work`. Phoenix exposes the same operations at `/settings/accounts`.
The daemon validates and atomically writes the shared configuration. The first
alias becomes active; signing into additional aliases does not select them.
Stock H uses only the active alias. An explicit switch persists across restart
and affects future stock requests, not a loaded MultiCodex pool. A slot cannot
be silently rebound to another account or workspace identity.

The file contains no tokens. An equivalent hand-written file (edit only while
H is stopped) looks like this:

```json
{
  "version": 1,
  "openai_codex": {
    "sources": ["personal", "work"],
    "active": "personal"
  }
}
```

Without configured aliases or an enabled pool, the manual credential chain is
unchanged. An enabled MultiCodex pool can boot before its accounts exist or
are signed in. Until a pool alias is signed in, only Codex inference is unavailable;
there is no fallback to a different billing identity. When signed-in pool
aliases are temporarily ineligible (for example, included quota is exhausted
while `allow_credits: false`, a workspace spend limit is reached, an auth
cooldown is active, or initial usage probing is still running), `/account`,
`hi account list`, `/model`, and web **Keys & accounts** surface the cached pool
eligibility status via sanitized status notes. By default (`wait_when_exhausted: true`), runs enter a
background wait state and resume automatically once a pooled account
becomes eligible (or immediately if you switch models with `/model`, or stop
cleanly with `Esc`/Stop). With `wait_when_exhausted: false`, runs pause
immediately with a specific diagnostic code (`codex_pool_credits_disabled`,
`codex_pool_quota_exhausted`, `codex_pool_workspace_blocked`,
`codex_pool_auth_cooldown`, or `codex_pool_checking_usage`). If sign-in looks healthy
but Codex reports `codex_pool_alias_mismatch`, compare `hi account list` with
MultiCodex's `settings.sources` in `extensions.json`. Use the exact alias
names, then restart the daemon. To use the stock active account instead,
disable the MultiCodex entry and restart. `/account` changes only the stock
selection; it cannot override the enabled pool.

With configured aliases, managed Codex uses SSE without opaque continuation
history. Stock selection never falls through to another alias or a manual
token; an enabled pool has its separate [bounded account-fallback policy](extensions/providers.md#narrow-adapter-contract).
To return to manual credentials, disable any pool and remove all managed aliases
with the owner account controls. Alternatively, with H stopped, remove
`accounts.json` and restart; that manual file removal does not erase vault files.

Device login needs no Codex executable, SDK, or Pi files. This **local-only,
opt-in** integration speaks the first-party Codex device protocol, not a stable
third-party API. Provider changes can break it. Don't deploy it as a hosted
sign-in service. To automatically select from accounts with observed quota or
credits, separately build and enable the [MultiCodex path extension](../extensions/multicodex/README.md).
`bin/h-daemon -ne` disables the extension but keeps stock account handling.

H manages `credentials/` in its data directory, using `0700`
for the directory and versioned `0600` files. Do not edit or copy live files or
restore an old refresh-token backup after rotation; sign in again. If a
refresh was interrupted or its result was lost, H requires sign-in rather than
reusing the old grant. This is OS-user protection, not a sandbox or keychain:
host tools and other processes under the same user can access the files. Use
`hi logout work`, `hi account remove work`, or `/logout work` to remove an alias
and its local credential file. `hi logout` without an alias removes the active
one; bare `/logout` opens a picker. Removal returns `login_busy` during an active
login or refresh for that alias. If the active alias is removed, the first
remaining configured alias becomes active. Removing the last alias disables
managed stock credentials and can expose the manual credential chain again;
an enabled pool still does not fall back to it. Local removal does **not** revoke
provider access; use ChatGPT account controls for revocation. See
[design and limits](extensions/providers.md).

### Manual access token

1. Provision a **current Codex OAuth access token** in the running daemon's
   `providers.json` (above), or in its process environment (below). Use the
   data directory of the daemon you actually attach to, not the workspace.
2. Start the daemon if needed (from a built checkout, `bin/h-daemon`),
   then launch `hi` from the project. In an existing conversation use `/model`
   and pick `openai_codex:gpt-6.1-sol` or another model your account can use.
   `default_model` in the file applies to new sessions; an explicit daemon
   model setting takes precedence. `openai-codex:<model>` is also accepted.
   If the picker shows **Codex sign-in required**, check the daemon's data
   directory, file permissions and token expiry. Listing a model is not an auth check.
3. Use SSE first (the default). If the copied token expires, replace the
   H-owned copy. Setting `"transport": "websocket"` is optional, not required
   for Codex setup.

If moving from Pi, copy only the selected account's values into H's file:
`access` → `access_token`, `accountId` → `account_id`, and `expires` →
`expires_at_ms` (MultiCodex uses `accessToken` and `expiresAt`). Do not copy
refresh tokens, the whole account store, or a symlink to it. H does not read Pi
files, run Pi, or refresh a copied token. Replace the H-owned copy when it
expires. Alternatively set `OPENAI_CODEX_ACCESS_TOKEN` and, if the account ID
cannot be derived from the token, `OPENAI_CODEX_ACCOUNT_ID`.

## Google Gemini Developer API & Vertex AI

For the Gemini Developer API (`google:`, configured via `/key set google <alias>`
or `GOOGLE_API_KEY`), H lists `google:gemini-4-neon`, `google:gemini-4-hydrogen`,
`google:gemini-4-carbon`, `google:gemini-4-argon`, and `google:gemini-3.8-flash`.
`gemini-4-neon` is bundled locally until upstream `llm_db` includes it. Neon
and Hydrogen support `xhigh` thinking natively; all Gemini 4 models use the
65,536-token synchronous stream output cap in H (not multi-hop long decode).

For Vertex AI, model IDs are `google_vertex:gemini-4-neon`,
`google_vertex:gemini-4-hydrogen`, `google_vertex:gemini-4-argon`,
and `google_vertex:gemini-4-carbon`, plus `google_vertex:gemini-3.8-flash`
(`google-vertex:` also works). These use
Vertex AI, not the Gemini Developer API (`google:`).

- **Project-scoped ADC:** set `GOOGLE_CLOUD_PROJECT` and optionally
  `GOOGLE_CLOUD_LOCATION` or `GOOGLE_CLOUD_REGION` (default `global`), or use the
  H file's `project_id` and `location`. Set up ADC with `gcloud auth
  application-default login`, or point `GOOGLE_APPLICATION_CREDENTIALS` at an
  ADC file explicitly provisioned for the daemon. H uses `gcloud` to obtain
  an access token; it does not initiate interactive login or reauth.
- **Vertex Express Mode:** set `GOOGLE_VERTEX_API_KEY` or `GOOGLE_CLOUD_API_KEY`,
  or put `api_key` in the H file. No project or region is needed. Remove the
  key from both the environment and the file to use ADC. `GOOGLE_API_KEY` is not
  used for Vertex.

Listing a model does not guarantee that the account, region, or project can use
it. Provider credentials are not stored in session records or sent to clients.
Hosts with shell tools can read these same-user credential files or invoke
other credential clients directly; H's own provider resolution rules are not
an OS isolation boundary.

## Implementation and fixture coverage

Sources: [model discovery](../lib/h/provider/model_discovery.ex),
[model listings](../lib/h/provider/model_listings.ex),
[named catalog](../lib/h/provider/compatible.ex),
[settings reader](../lib/h/provider/settings.ex), and
[account service](../lib/h/accounts.ex).
[Discovery tests](../test/h/provider_model_discovery_test.exs),
[named-provider tests](../test/h/compatible_provider_test.exs),
[OpenRouter tests](../test/h/open_router_stream_test.exs),
[account-removal tests](../test/h/accounts_remove_test.exs), and
[ReqLLM request tests](../test/h/provider_req_llm_test.exs) use disposable state
and fake transports. They verify H's local contracts, not current provider
availability, entitlement or billing.
