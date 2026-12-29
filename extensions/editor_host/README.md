# EditorHost Extension

Optional API-1 path-loaded live tool-host broker extension (`"editor_host"`).

Exposes:
- `Extensions.EditorHost`: `H.Extension` and `H.Extension.StatusProjection` (`namespace: "editor_host"`).
- `Extensions.EditorHost.Broker`: owner-paired short-lived single-claim host grants (SHA-256 + `Plug.Crypto.secure_compare/2`), workspace-bound pairing, monotonic `host_generation` fencing, process monitoring, concurrency capping, and invocation timeout/disconnect handling.
- `Extensions.EditorHost.Harness` (`id: "editor_coding"`): standard `H.Harness.Coding` tools plus `editor_buffer_summary` (unchanged).
- `Extensions.EditorHost.CodeModeHarness` (`id: "editor_code_mode"`): opt-in `H.Harness.CodeMode` tools plus `editor_buffer_summary`, discoverable as `editor.buffer_summary`.
- `Extensions.EditorHost.BufferSummaryTool` (`name: "editor_buffer_summary"`): bounded live buffer summary proxy requiring an `expected_revision` precondition.

## Build & Check

```sh
mix check
mix test
mix extension.build
```

Configure in `<data_dir>/extensions.json` using the built artifact path:

```json
{
  "version": 1,
  "extensions": [
    {
      "path": "/absolute/path/to/dist/editor_host",
      "settings": {
        "grant_ttl_ms": 60000,
        "invocation_timeout_ms": 5000,
        "max_summary_bytes": 16384
      }
    }
  ]
}
```

## Opt-in Editor Code Mode

Installing this extension registers **both** profiles; it does not switch existing
sessions. Select `"harness_id": "editor_code_mode"` when creating a session to use
Code Mode discovery and live calls with the editor adapter. `editor_coding` retains its
existing tools and behavior. Explicit profile tool selections and agent `tools`
overrides are preserved, including an empty selection.

The adapter's trusted, static `H.Tool.code_mode/0` metadata identifies
`editor.buffer_summary` (version 1). Its argument schema, read-only status, and
safe replay policy come from the existing tool callbacks. Discover the contract
with `discover` search/describe or `await api(query)` inside code, using the same
argument schema:

```javascript
await api({op: 'describe', ids: ['editor.buffer_summary']});
try {
  const result = await tools.call('editor.buffer_summary', {
    path: input.path,
    expected_revision: input.expected_revision,
    max_lines: 20
  });
  return {content: result.content, truncated: result.truncated,
          is_error: result.is_error, diagnostic: result.diagnostic};
} catch (error) {
  return {code: error.code, message: error.message};
}
```

This awaits a live editor call returning the six-field envelope
`{function, content, value, truncated, is_error, diagnostic}`. Extension `value`
is null; only bounded public text is projected in `content`, not arbitrary broker
details. Tool failures reject with `{code, message}`. Code evaluation requires
the optional Code Mode runner (see the core
[Code Mode documentation](../../docs/architecture/code-mode.md)); discovery and
direct tool calls do not require that runner. No MCP or new network dependency
is involved.

### Trust, catalogue presence, and availability

- A path-loaded extension is **trusted daemon code**, not sandboxed workspace or
  model content. Only install extensions you trust. Static metadata is not
  obtained from the editor host, workspace files, model arguments, or a remote
  catalogue. The host cannot register arbitrary executable functions.
- Catalogue scope is the intersection of selected tool capabilities and the
  host's registered tool map. The installed contract can be discoverable without
  a live editor connection. Discovery neither pairs a host nor grants execution
  authority. Module bindings stay runtime-only; public metadata and live results contain
  no broker PID, host handle, pairing token, or credentials.
- An unpaired/unavailable host produces `tool_unavailable` on execution, not a
  synthetic pending connection. Installed catalogue metadata is not a connection
  status. Existing broker status projection reports live connection state
  separately. Pairing still uses the trusted owner grant flow and binds a host to
  its workspace and generation.
- Execution still requires a non-empty `expected_revision`; the broker checks
  the reply's revision and bounds/sanitizes the summary. The existing safe replay
  contract does not waive that precondition. A discovered definition does not bypass current grants or argument validation.
  Live JavaScript is not automatically restarted after interruption; do not infer
  replay of editor calls from the adapter’s safe replay metadata.

The extension tests cover static metadata, profile selection/overrides, and
catalogue discovery → argument validation → direct `H.Tool.execute/2` against a
paired fake host with a disposable broker/workspace. That direct adapter test
is **not** a durability, WASM-runner, or coordinator restart test; core owns
live bridge integration and interruption coverage.
