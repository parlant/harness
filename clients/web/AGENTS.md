# HWeb (`clients/web`)

- Phoenix 1.8 / LiveView 1.2 web workbench (`:harness_web`, `HWeb.*`). Inherits root `AGENTS.md`. Read [`research/style-guides/phoenix-liveview-readability.md`](../../research/style-guides/phoenix-liveview-readability.md) before editing LiveViews or `.heex` templates, and `deps/phoenix/usage-rules/liveview.md` when touching streams, forms, or JS hooks.
- Never break HEEx change tracking: no top-level `<% var = ... %>` variable bindings in `.heex` and never pass the raw `assigns` map into helper functions (`helper(assigns)`). Derive view assigns explicitly via `assign/3` when inputs change and pass explicit `attr`s to `Phoenix.Component`s.
- Normalize wire payloads once in `HWeb.Backend` (`InVM` and `HTTP` must return identical shapes); never probe `map[:key] || map["key"]` across LiveViews.
- Group related ephemeral UI state (modals, pickers, tree, fork-edit) into cohesive structs or reset helpers rather than sprawling flat assigns; extract pure parsing/reducers out of LiveView modules.
- Run commands with `cwd` set to `clients/web` and `MIX_BUILD_PATH=/private/tmp/<unique-web-build>`: `mix format`, `mix compile --warnings-as-errors`, and `mix test` (defaults to `--no-start`).
