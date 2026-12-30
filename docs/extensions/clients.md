# Clients: owner interactions and extension status

[Extensions index](../extensions.md) · [Current wire protocol](../protocol.md) · [Current `hi` status templates](../hi/status.md)

## Existing: what clients own

`hi` owns editing, navigation, and presentation. It calls the owner-authenticated API and follows the durable conversation cursor; Phoenix calls H via `HWeb.Backend.InVM` or out-of-VM `HWeb.Backend.HTTP`. `hi.json` supports local MiniJinja status templates, opt-in `"extension_status": true` polling, user-authored JSON themes (`<data_dir>/themes/<name>.json`), and `/reload` rollback; `<data_dir>/prompts/<name>.md` provides `/prompt:<name>` templates. There is no in-process terminal plugin ABI. Separately, [`hi <name>` can launch a trusted `hi-<name>` executable from `PATH`](../hi/import.md); that subprocess runs with the invoking OS user's authority. A client detaching does not stop a daemon task or become its owner.

## Implemented: device login

`/login [openai_codex [source]]` discovers configured aliases, or directly starts
a login for the selected alias. `openai-codex` is accepted as an alias. H
owns [device authorization and credential management](providers.md#implemented-credentials-in-core-policy-in-the-extension).
`hi` shows the fixed HTTPS URL and one-time user code in a focused overlay;
it never opens a browser or copies the code automatically. Escape requests
cancellation. A late cancel after successful installation shows completion
instead. `/account [source]` switches the stock alias, not the extension's pool order. `/model` is a separate action.

| Owner endpoint under `/api/v1` | Inputs → outputs |
|---|---|
| `GET /provider-logins` | `providers`: configured provider IDs, `device_code_v1` interaction, and source aliases with local availability and stock `active` status. No provider I/O. |
| `POST /provider-logins/start` | `provider`, `request_id`, optional `source` (defaults to the active stock alias or `default` on first login) → operation view; creates a valid missing alias. Same request ID and normalized inputs deduplicate while active and for 60 seconds after completion. |
| `POST /provider-logins/status` | `operation` → current or terminal operation view. No provider I/O. |
| `POST /provider-logins/cancel` | `operation` → terminal view, not necessarily `cancelled` if the result already settled. |
| `POST /provider-accounts/add` | `source` → `{ "source": "alias" }`. Idempotently adds a local alias without provider I/O. |
| `POST /provider-accounts/activate` | `source` → `{ "active": "alias" }`. Persists stock selection for future requests; does not change a pool or login flow. |
| `POST /provider-accounts/remove` | `source` → `{ "removed": "alias", "active": "remaining-alias" }` (`active` may be `null`). Removes a Codex alias and its stored credential (`hi logout` / `/logout`); returns `409` `login_busy` during login or refresh for that alias. Does not revoke provider access. |
| `POST /provider-accounts/credits` | `allow_credits` (boolean) → `{ "allow_credits": true }` or `{ "allow_credits": false }`. Persists the choice and notifies an active policy supporting `set_allow_credits/1`. |
| `POST /provider-keys/remove` | `provider`, `source` → `{ "provider": "...", "removed": "alias", ... }`. Removes a saved API-key profile (`hi key remove` / `/key remove`). |

An operation view contains `operation`, `source` and `state` (`starting`,
`pending`, `complete`, `expired`, `cancelled`, or `failed`). Active responses
include `expires_in_ms`, `poll_after_ms`, and in the verification phase,
`verification_url` and `user_code`. Failed responses may include a sanitized
`reason`. Responses use `Cache-Control: no-store`. Clients must keep the
operation reference in POST bodies, not log it or put it in URLs. It
correlates a flow; it does not isolate separately attached owners of one daemon.
On ambiguous start retry only the same request ID. If the daemon restarts, the
flow is gone. Closing the terminal does not cancel; an unfinished login expires
under the daemon's independent deadline. Device instructions and credentials do
not enter session records or SSE.

## Implemented: opt-in extension status projection (`GET /sessions/:sid/conversations/:cid/extension-status`)

`GET /api/v1/sessions/:sid/conversations/:cid/extension-status` returns a read-only **snapshot** for the requested conversation and its configured model (`H.Extension.StatusProjection`). It returns `version`, scope, the minimum positive remaining TTL (`max_age_ms`, default 5000 when empty), and namespaced scalar values from package projections (`MultiCodex` `account_pool` and `EditorHost` `editor_host`). The callback contract requires cached reads without provider I/O or transcript mutation; expired or invalid namespaces are omitted. The collector calls trusted projections synchronously and catches failures, but imposes no independent callback deadline or maximum TTL. Each package must bound its own cache access.

```json
{
  "version": 1,
  "session_id": "demo",
  "conversation_id": "1",
  "model": "openai_codex:gpt-6.2-sol",
  "max_age_ms": 5000,
  "extensions": {
    "account_pool": {"state": "available", "eligible_sources": 2}
  }
}
```

`hi` polls only when `<data_dir>/hi.json` sets `"extension_status": true` (default `false`), keeping at most one request in flight, fencing responses by `(session_id, conversation_id, model, config_gen)`, expiring data after `max_age_ms`, and leaving the conversation SSE cursor untouched:

```json
{
  "extension_status": true,
  "status_lines_append": ["{% if extensions.account_pool is defined and extensions.account_pool.eligible_sources is defined %}Eligible accounts: {{ extensions.account_pool.eligible_sources }}{% endif %}"]
}
```

The client supplies `extensions` as an empty map when no projection is available, so guarded optional namespaces work in strict MiniJinja. Typos in top-level fields remain errors. Keep local template validation, control escaping, output budgets and clipping. The terminal status endpoint does not install executable templates or force a widget. There are no dynamically installed Rust libraries, embedded configuration language, extension-defined slash-command handlers or remotely supplied forms. See [dynamic configuration](../hi/dynamic-config.md) for separate, local presentation ideas.

## Implemented: `:web` extensions in `hiweb` (`HWeb`)

Trusted startup packages loaded from `<data_dir>/extensions.json` may declare an optional `:web` contribution in `H.Extension.configure/2`, validated at daemon boot by `H.Extensions.Web`. Rendering requires the modules and registrations in the Phoenix VM; connecting an HTTP backend does not download code or assets from the daemon's extension-summary endpoint.

- `:pages` — list of `%{slug: slug, module: mod}` (optional `title: binary`). `slug` matches `~r/\A[a-z][a-z0-9._-]{0,63}\z/` and must be globally unique across active extensions. `mod` must implement `HWeb.Extension.Page` (`render/1` required; `mount/3`, `handle_params/3`, `handle_event/3`, `handle_info/2` optional) and is mounted behind owner authentication at `/ext/:slug` and `/ext/:slug/*subpath` via `HWeb.ExtensionLive`. `HWeb.Extension.shell/1` wraps the page with `HWeb.Layouts.app_bar/1` and `.ext-page-main`.
- `:nav_items` — list of `%{id: id, label: label, slug: slug}` (or `path: "/ext/" <> slug`; optional `order: integer` defaulting to `50`, optional `section: term` defaulting to `{:ext, slug}`). Rendered in `#app-menu` sorted by `{order, label, id}` with `aria-current="page"` when active.
- `:session_sidebar` — list of `%{id: id, position: pos, module: mod}` (optional `function: atom` defaulting to `:render`, optional `order: integer` defaulting to `50`). `position` is `:top`, `:bottom`, `{:before, target_id}`, or `{:after, target_id}` targeting built-in anchors (`"session-meta"`, `"session-lineage"`, `"session-tags"`, `"session-agent"`, `"session-conversations"`, `"session-inbox-switcher"`) or another sidebar item ID. `HWeb.Extensions.order_sidebar_items/2` resolves dependencies iteratively (falling back to appending unresolved targets/cycles at the end) and renders each slot in `<div id={"ext-sidebar-" <> id} class="ext-sidebar-slot">` with `%{id: id, ext_id: ext_id, sidebar: sidebar_context}`.
- `:stylesheets` and `:scripts` — relative `.css` and `.js`/`.mjs` paths verified at boot to exist as regular non-symlink files inside `<package_path>/priv/static`. Served read-only at `/ext-assets/:ext_id/*path` by `HWeb.Plugs.ExtensionAssets` (`404` on traversal/symlinks/unknown files). Stylesheets are linked in `root.html.heex`, and scripts are imported by `app.js` via `<meta name="h-ext-scripts">` before connecting `LiveSocket` (core `Hooks` take precedence over extension hooks).
- The supplied template's `Mix.Tasks.Extension.Build` copies regular files under `priv/static` into the built package artifact (`<output>/priv/static`).

Web contributions have a stronger trust requirement than terminal status values: page/sidebar modules execute in Phoenix, and JavaScript runs in the owner's browser origin. They are not sandboxed by callback validation or owner authentication. `/ext-assets` is served before router authentication and can expose regular `.css`, `.js`, `.mjs`, `.svg`, `.json`, `.woff2`, and `.png` files in the registered static directory, not just the declared stylesheet/script entry points. Never package secrets there. Keep the artifact and its parent directories trusted and stable while serving it.

## Verification

[Account tests](../../test/h/accounts_test.exs) and [removal tests](../../test/h/accounts_remove_test.exs) cover fake device replies, owner authentication, cancellation, dedupe, redaction and removal. [Extension seam tests](../../test/h/extension_seams_test.exs) cover HTTP discovery and projection validation; [terminal status tests](../../clients/tui/src/hi/status.rs) cover opt-in polling, scope fencing, expiry and unsupported endpoints. [Web tests](../../clients/web/test/h_web/live/extension_live_test.exs) cover authenticated pages, sidebar rendering and static assets. These fixtures do not establish live provider interoperability or isolation of trusted extension code. Preserve compatibility checks for missing namespaces, model changes and `/reload`; watching a status row must not dispatch inference or poll provider quota.
