# H standalone bundle

Keep this directory together. `bin/hi` starts the daemon via its sibling
`bin/h-daemon`, using the runtime included here. No Mix or Elixir installation
is needed to run the bundle. Keep `bin/hi-exec` alongside them: it is the native daemon parent/OS bridge
and provides bounded legacy directory enumeration without using OTP's shared
file server. The progressive workspace picker uses the bundled Scandir NIF
in-process; not every filesystem operation passes through the bridge.
On macOS, H.app places this helper at `Contents/MacOS/hi-exec` and includes a
**Permissions & Setup…** menu guide. Prefer `/Applications/H.app` with a stable
Developer ID signature for app-managed permissions; standalone versioned
releases do not acquire that identity through a symlink. The app launches its
embedded daemon through this live bridge; the standalone `bin/hi-exec` link
resolves to that same app helper. The **Permissions & Setup…** guide links to
system settings but does not grant permissions or migrate an external service.
Other protected OS capabilities remain separate, not implied by this bridge.

```sh
./bin/hi daemon start       # foreground, Ctrl+C to stop
./bin/hi daemon status      # in a second terminal
./bin/hi login              # optional Codex device login, no session needed
```

With `bin` on `PATH`, `hi import --harness pi` runs the bundled `hi-import`
client to copy pi history into the running daemon as read-only archives.
`hi mcp` and `hi-mcp` access explicitly configured HTTPS MCP APIs without
registering MCP tools in the agent; see [CLI MCP setup](../docs/hi/mcp.md).

The bundled runtime does not put its internal Erlang tools on the `PATH`
used by host shell commands. It prepends its own `bin` to that PATH so
`hi-mcp` is callable from H's `bash` tool. Supply your normal development toolchain on the
launcher's `PATH` if a workspace needs it.

Run `bin/hi` from the project directory using its full path, or add the bundle's
`bin` directory to PATH. The daemon uses `H_DATA_DIR` or `~/.local/share/h` by
default. Use the same directory to retain your existing sessions, settings and
credentials, and stop any other daemon using that directory before starting.

The bundle also includes `bin/hi-code-mode`, a source-built QuickJS/WASM runner
for the opt-in **Code Mode** harness. Keep it alongside `h-daemon`; it is selected
automatically, with no Node fallback. It prepares bounded plans whose effects
use ordinary H approvals and leases. Host tools retain their delegated authority.
Runner build/limits are documented in `share/code-mode/README.md`.

The same daemon serves the web inbox at <http://127.0.0.1:4200/inbox>.
Sign in with `<data_dir>/auth.token`. Set `H_WEB_PORT` to choose another
port, or `H_WEB=0` to run without the web listener. To bind both services
to specific addresses, set `{"bind_addresses":["127.0.0.1","10.10.10.4"]}` in
`<data_dir>/network.json` and restart. Use non-loopback addresses only on
trusted, encrypted networks; these listeners serve plain HTTP.

On macOS, `bin/hi daemon install-service` installs a per-user LaunchAgent. Move
the bundle to a stable path before installing the service. `daemon restart-service` and
`daemon uninstall-service` cooperatively drain in-flight work before stopping that job (pass `--idle-only` to refuse when busy). The job starts at login and after
abnormal exits. `daemon start-service` starts it after an intentional stop. `daemon restart` restarts a standalone
foreground daemon after cooperative drain.

`BUILD_MANIFEST.json` records the source commit, version, target architecture,
and bundled OTP/Elixir versions for this build.

`extensions/multicodex` is an optional artifact; it is not enabled by the
bundle. Existing configurations are left intact. `bin/hi daemon start
--no-extensions` skips path extensions while keeping stock account management.
