# `hi-mcp`: HTTPS MCP API from the shell

`hi-mcp` and `hi mcp` run the same CLI. They do **not** register tools in H's model toolspace, start server programs, or install software. An agent can invoke `hi-mcp` using H's existing `bash` tool: this is an **unsafe shell effect**, not native per-MCP-call authorization. `hi mcp` launches the adjacent bundled `h-daemon` in MCP CLI mode; a client-only Cargo install cannot provide that launcher. `hi-mcp` is the bundle's wrapper for the same CLI. The daemon service need not be running for CLI use. Remote execution hosts require their own H bundle and configuration.

## Manage endpoints

```sh
hi mcp --help
hi-mcp servers
hi-mcp inspect example
hi-mcp add example --url https://mcp.example.com/mcp --token-env EXAMPLE_MCP_TOKEN
hi-mcp modify example --url https://new.example.com/mcp
hi-mcp remove example
hi-mcp add shared --scope global --url https://mcp.example.com/mcp
hi-mcp modify shared --scope global --token-env SHARED_MCP_TOKEN
hi-mcp remove shared --scope global
```

Edits default to the **current folder**; `--scope global` selects the dotfiles catalog. `--cwd /absolute/folder` selects an exact existing folder and must come **before** the subcommand, e.g. `hi mcp --cwd /absolute/folder servers`. When calling from H's `bash` tool, also set the bash call's `cwd` to obtain the correct workspace lease. `modify` and `remove` act only on the chosen scope. Removing a folder override reveals the matching global entry. `servers` lists effective IDs and scopes; `inspect` prints the URL and credential **variable name**, not its value.

The CLI reads only `FOLDER/.hi/mcp-servers.json` and `$HOME/.config/hi/mcp-servers.json`, with folder IDs overriding global IDs. It does **not** walk ancestor directories. Missing catalogs are empty; invalid or insecure catalogs fail closed. The immediate config directory and file must have no group/other permissions (normally `0700` and `0600`); symlinked catalogs/directories and multiply linked catalog files are rejected. Catalogs are bounded to 128 KiB and 32 server entries per scope. Edits use atomic replacement; concurrent CLI writers are not serialized, so don't edit the same catalog concurrently.

An example catalog:

```json
{"version":1,"servers":{"example":{"url":"https://mcp.example.com/mcp","token_env":"EXAMPLE_MCP_TOKEN"}}}
```

Only HTTPS URLs (port 443, no embedded credentials, query, or fragment) are accepted. `token_env` is optional and names an environment variable that must already be set when contacting the server. Names must match `[A-Z][A-Z0-9_]{0,63}`; the `H_`, `OPENAI_`, and `ANTHROPIC_` prefixes are rejected. This is a naming guard, not proof that the value is safe to forward. No token, executable command, or shell installer belongs in configuration. `inspect` and `servers` make no network calls. **Review folder entries before using `tools` or `call`**: a checkout's configuration can cause requests to its chosen remote host, forwarding the selected credential and potentially private tool arguments. A model mention is not permission to trust a URL. The CLI has no network sandbox or DNS/loopback allowlist; use only endpoints you explicitly trust. Never pass H owner credentials as MCP credentials.

## Discover and call

```sh
hi-mcp tools example
hi-mcp call example register --args '{"name":"demo"}'
```

Each invocation negotiates MCP version `2025-03-26` over HTTPS, sends `notifications/initialized`, then lists tools (and for `call`, invokes an advertised name). It emits one JSON result on stdout on success. Requests have 10-second transport deadlines, 1 MiB response limits, no retries, and no redirects; discovery is bounded to eight pages and 256 tools. CLI `--args` must be a JSON object of at most 1 MiB. These are per-request bounds, not a single 10-second deadline for the whole invocation; a call timeout is ambiguous and **must not** be replayed automatically. Tool metadata and results are untrusted content and may contain private data.

**Compatibility limit:** this first bridge accepts only MCP servers returning `application/json` JSON-RPC responses. It does not process `text/event-stream` SSE responses, server-initiated requests, OAuth, resources/prompts, or MCP session teardown. It is not a general Streamable HTTP implementation; test compatibility with your endpoint. Native session permissions, schema-driven approvals, and durable MCP intent/recovery are not provided. See the [native integration proposal](../architecture/mcp.md) for ideas, not implemented behavior.

Implementation evidence: [CLI](../../lib/h/mcp/cli.ex), [configuration](../../lib/h/mcp/config.ex), [HTTP](../../lib/h/mcp/http.ex), and [fake-endpoint tests](../../test/h/mcp_test.exs), audited at 0.11.0 (`4cebf8a`).
