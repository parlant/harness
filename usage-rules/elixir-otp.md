# Elixir & BEAM/OTP Rules for `:harness`

## Control Flow & Data Boundaries

- Chain fallible operations with tagged tuples (`:ok`, `{:ok, value}`, `{:error, reason}`) in `with`. Wrap bare boolean checks into small private helpers returning tagged errors instead of matching `true <- ...` with multi-branch `else` blocks.
- Match on function heads and guards rather than nesting `case`/`if` pyramids. Remember `%{}` matches **any** map; guard empty maps with `map_size(map) == 0`.
- Keep pipes linear: start with a pure value, pipe multi-step pipelines directly into `|> case do` rather than introducing throwaway one-use local variables (`result = ...; case result do`), avoid single-step pipes (`x |> foo()`), avoid multi-line anonymous `then(fn ... end)` chains (extract named `maybe_*` helpers), and prepend `[item | acc]` + `Enum.reverse/1` or `Enum.map_reduce/3` instead of `acc ++ [item]` in loops.
- Normalize external JSON/query maps **once at the boundary** into structs or canonically keyed maps through `H.Schema` (`H.Schema.validate_map/2`, `H.Schema.cast_struct/3`, `H.Schema.extract_fields/2`, `H.Schema.fetch_field/2`, `H.Schema.to_json_map/2`). Never copy-paste private `fetch_field` / `fetch_arg` / `param_get` / `put_if_present` / `stringify_json` helpers across boundary modules, and inside domain modules access struct fields assertively (`task.status`) without probing dual keys (`map[:key] || map["key"]`).
- Use structs (`@enforce_keys`, < 32 fields) for fixed-shape domain concepts, and explicit atoms (`:steer` / `:follow_up`, `:fork_only` / `:fork_and_submit`) instead of positional boolean flags.
- Use strict `and`/`or`/`not` for booleans. Name predicates `foo?` (never `is_foo`, which is reserved for guards) and raising variants `foo!`.

## OTP Processes & Testing

- Maintain a **1:1 module-to-file relationship** (`H.Foo.Bar` lives in `lib/h/foo/bar.ex`). Never group sibling `defmodule`s or nest supervisors, `GenServer`s, `Plug` routers, `LiveComponent`s, or `@behaviour` contracts inside another module's file (at most, a tiny data-only `defstruct` / `defexception` wrapper tightly owned by the module is acceptable).
- Keep state transitions, triage projections, and wire formatting in pure functions; keep `GenServer` callbacks thin and non-blocking (avoid filesystem syscalls or heavy serialization inside `handle_call` hot paths when pure pre/post-work suffices).
- Spawn `Task.Supervisor` workers via explicit MFA (`Task.Supervisor.start_child(sup, Mod, :fun, [spec])`) or a minimal spec map built outside the closure — never reference `state` inside a worker closure (which deep-copies the entire `GenServer` state across heaps).
- Encapsulate process calls behind public functions on the owning module (`Mod.action(server, ...)`), never scattered `GenServer.call/3` across callers.
- In `--no-start` tests, start only required processes via `start_supervised!/1`. Synchronize with `Process.monitor/1` + `assert_receive {:DOWN, ...}` or `:sys.get_state/1`, never `Process.sleep/1`.
