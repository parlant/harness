# Local configuration and reload in `hi`

**Implemented in 0.11.0:** user-owned JSON settings, status templates,
keybindings, themes, and Markdown prompt templates. Configuration is local to
this terminal client; it is not session policy and does not execute Lua, Rhai,
or arbitrary status callbacks.

## Current configuration

`hi` reads its selected data directory (`--data-dir`, `H_DATA_DIR`, or
`~/.local/share/h`), not the session workspace:

| File | Purpose |
|---|---|
| `hi.json` | `status_lines`, `status_lines_append`, `theme`, and `extension_status` settings |
| `hi-keybindings.json` | Named application-action bindings; `/hotkeys` shows active bindings |
| `themes/<name>.json` | Custom data-only themes, alongside the built-in themes |
| `prompts/<name>.md` | Text templates expanded by `/prompt:name`; `/prompts` browses them |

For example, this `hi.json` keeps the built-in footer, appends the environment,
and selects the light theme:

```json
{
  "theme": "light",
  "status_lines_append": ["{{ env_id }}"],
  "extension_status": false
}
```

Save the file and run `/reload`. Status templates, keybindings, theme, and
extension-status opt-in are validated as one candidate before replacing the
active settings. Bad JSON, unknown fields, invalid templates/themes, or
conflicting bindings leave those previous settings active and open an error
picker. Prompt discovery runs separately, even if the settings candidate fails.
There is no automatic file watcher. `/theme <name>` changes the live theme;
save the selection in `hi.json` to keep it across reloads and launches.

Templates respond to live fields without executing local programs. Optional
`"extension_status": true` allows background reads of the daemon's bounded,
cached extension projection; it does not install or enable daemon packages.
See [status fields and limits](status.md) and
[themes/prompts](management.md#local-themes-and-prompt-templates).
The implementation is in [preferences](../../clients/tui/src/hi/preferences.rs)
and [reload dispatch](../../clients/tui/src/hi/app.rs), with tests beside them.

An external dotfiles script can generate these files today: write atomically,
then explicitly `/reload`. `hi` does not run the generator, and only the
resulting templates respond to live state. This is the simplest way to reuse
settings without adding an executable client extension API.

## Unimplemented option: executable user configuration

No `hi.lua` or embedded script runtime ships. If a concrete need cannot be met
by JSON generation, a future opt-in language could return the same settings on
explicit reload. That is a proposal, not a promised interface or scheduled work.

Useful references are [Neovim's statusline](https://neovim.io/doc/user/options/#'statusline')
for combining strings and expressions, and
[WezTerm's update-status event](https://wezterm.org/config/lua/window-events/update-status.html)
for allowing only one outstanding callback. Possible implementation choices
include [Lua via mlua](https://docs.rs/mlua/latest/mlua/struct.Lua.html) or
[Rhai](https://rhai.rs/book/safety/), but neither a worker thread nor a subprocess
with the user's permissions is a security sandbox.

Any future live callback should receive only a versioned, read-only field
snapshot, run off the paint loop with bounded work/output and one job in flight,
discard stale results after target/config changes, and fall back to declarative
rows on failure. Never discover executable configuration in a checkout or
remote workspace. Do not expose credentials, draft/transcript content, process
handles, filesystem/network/shell/FFI access, or daemon mutations to a status
callback. These are design constraints, not claims about implemented isolation.
