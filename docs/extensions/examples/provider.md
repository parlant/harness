# Add a model provider without an extension package

Use this path when your service supports **OpenAI Chat Completions SSE and tool calls**. It does not install a new BEAM provider adapter or accept arbitrary transport protocols.

1. Copy [the catalog example](../../../examples/providers/openai-compatible.json) to `<data_dir>/openai-compatible.json`. Replace `https://router.example.invalid/v1`, the provider name and model IDs with your service's actual endpoint and limits. Merge under `providers` if a catalog already exists. Keep this file free of credentials and writable only by its owner.
2. Validate before restarting: `h-daemon --data-dir <data_dir> --check-config`. Restart the daemon to load the catalog. For a live daemon the owner web **Providers** settings can stage a catalog change, but its effect still requires a restart.
3. In `hi`, run `/key set example-router work` and paste the key **only into the masked prompt**, or use the web **Keys & accounts** settings. Never paste a key into a chat message or this JSON file. Select `example-router:gpt-5-example` with `/model` (or the web model picker). Saving a key does not select a model or dispatch a request.
4. Check the catalog and account status without calling the real provider. For a functional test, use a local fake Chat Completions SSE endpoint and a disposable data directory. Only make a paid call after checking the provider's terms and costs.

Provider IDs identify a trust boundary: do not repoint an existing ID with saved keys to another service. An interrupted named-provider request is not automatically replayed. See [the full named-provider contract](../../providers.md#named-openai-compatible-providers) for exact schema, key precedence, restart, and rollback rules. Specialized Codex account selection via MultiCodex is a different API, **not** a general provider adapter.
