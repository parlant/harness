# Elixir Module Decomposition & Cohesive Facades

When a module grows past ~800–1,000 lines (`H.Daemon`, `H.Catalog`, `H.Session.Server.Generation`, `HWeb.SessionLive`), humans and coding agents lose the ability to hold its invariants in working memory. Edits begin duplicating helpers, threading 10-argument parameter lists, and mixing unrelated abstraction levels.

At the same time, **bad** decomposition — creating dozens of 20-line pass-through wrapper modules or premature `@behaviour` callbacks with only a single implementation — makes navigation *worse* by scattering locality.

---

## 1. Split large modules by domain cohesion ("thought concerns"), keep one clear facade

A public context or coordinator (`H.Daemon`, `H.Catalog`, `H.Session.Server`) should act as a **readable table of contents**: public `@doc` + `@spec` entry points at the top, delegating cohesive sub-domains to focused internal modules.

Good seams for splitting a large module:
- **Pure wire formatting / projection** vs **stateful runtime storage** (e.g. `H.Catalog.Wire` vs `H.Catalog.Store` vs `H.Catalog`).
- **Self-contained workflows** with their own locking or state rules (e.g. `H.Daemon.Workspace`, `H.Daemon.Review`, `H.Daemon.ColdSession`).
- **Distinct protocol phases** (e.g. separating compaction request building & settlement from normal assistant generation turns).

### Bad

```elixir
defmodule H.Catalog do
  use GenServer
  # 1,600+ lines mixing:
  # - wire_session/2 JSON map formatting (atom & string variants)
  # - directory tree count aggregation
  # - branch attention triage state machine
  # - atomic temp-file fsync JSON persistence
  # - GenServer callbacks & Registry probes
end
```

### Good

```elixir
defmodule H.Catalog do
  @moduledoc "Session metadata index backed by ETS for concurrent reads."
  use GenServer

  alias H.Catalog.{Store, Triage, Wire}

  defdelegate wire_session(entry, opts \\ []), to: Wire
  defdelegate wire_sessions(entries, opts \\ []), to: Wire
  # Thin GenServer callbacks coordinating ETS, Store, and Triage
end
```

---

## 2. Avoid semantic-light wrappers and premature behaviours

Locality matters. Do **not** extract a private one-line helper or a separate module unless it:
1. Names a non-obvious domain rule or invariant,
2. Eliminates real duplication across multiple call sites, or
3. Isolates recursion / multi-clause pattern matching.

Similarly, introduce a `@behaviour` only when multiple concrete implementations exist (such as `H.Storage` → `File` / `Memory`, `H.Provider` → `ReqLLM` / `Fake`, `H.ExecutionEnv` → `Host` / `Remote`, `H.Tool`). Pass dependencies explicitly via `opts \\ []` rather than global application environment mutation so tests run isolated and concurrent.

### Bad

```elixir
# Semantic-light private passthroughs that add indirection without meaning:
defp get_home, do: System.user_home!()
defp fetch_map(map, key), do: Map.fetch(map, key)
defp encode_json!(val), do: Jason.encode!(val)
```

### Good

```elixir
# Inline standard-library calls directly; save helpers for real domain semantics:
home = System.user_home!()
Jason.encode!(payload)
```

---

## 3. Replace long positional parameter lists with cohesive context structs/maps

Functions with 6–9 positional parameters (`auto_boundary(entries, request, cwd, auto_compaction, keep_recent_chars, provider_mod, provider_config)`) are error-prone to read and refactor, especially when multiple arguments share the same primitive type (strings or integers).

Group related configuration or call context into a domain struct or map when parameters travel together across functions.

### Bad

```elixir
def stage_fork(from, cid, req_id, fp, args, state, submit_after?)
```

### Good

```elixir
def stage_fork(from, %CommandContext{cid: cid, request_id: req_id, fingerprint: fp}, args, mode, state)
    when mode in [:fork_only, :fork_and_submit]
```

---

## 4. One module per file (`1:1` file-to-module mapping)

Every Elixir module (`H.Foo.Bar`) must live in its own snake_case path (`lib/h/foo/bar.ex`; and under `elixirc_paths(:test)`, `H.Test.Foo` lives in `test/support/test/foo.ex` and `H.Storage.Conformance` in `test/support/storage/conformance.ex`). Do **not** pack sibling `defmodule`s (`H.Daemon.Instance`, `H.Daemon.Runtime`, `H.Daemon.Boot`) or nested process/router/plug/behaviour modules (`Router`, `AuthPlug`, `UnixListener`, `Observer`) into a single `.ex` file:
- A 1:1 mapping lets humans and coding agents jump straight from a module name in a stacktrace, supervision child spec, or alias to its exact file without grepping.
- Separate files isolate Elixir compile-time dependencies (`mix xref`), preventing unnecessary recompilation chains or cyclic compile deadlocks.
- In `:harness`, register every new public module under `groups_for_modules` in root `mix.exs` so HexDocs stays organized; mark internal helper sub-modules `@moduledoc false`.
- **Narrow exception:** tiny, private data-only `defstruct` / `defexception` wrappers (e.g. a 5-line `%Redacted{}` `Inspect` wrapper or `%UnscriptedRequestError{}` exception tightly bound to its owning module) may stay nested only when they have zero process, Plug, LiveComponent, or behaviour logic of their own. When in doubt, extract to a separate file.

### Bad

```elixir
# lib/h/daemon/instance.ex — hides three distinct OTP processes in one file!
defmodule H.Daemon.Instance do
  use Supervisor
  # ...
end

defmodule H.Daemon.Runtime do
  use Supervisor
  # ...
end

defmodule H.Daemon.Boot do
  use GenServer
  # ...
end
```

### Good

```text
lib/h/daemon/instance.ex  -> defmodule H.Daemon.Instance
lib/h/daemon/runtime.ex   -> defmodule H.Daemon.Runtime
lib/h/daemon/boot.ex      -> defmodule H.Daemon.Boot
```

---

## 5. Module layout convention

Within each module, maintain a predictable top-to-bottom reading order so reviewers always know where to look:
1. `@moduledoc` (concise responsibility and boundary invariants; keep proposals out of moduledocs)
2. `@behaviour` / `use` / `import` / `require` / `alias`
3. Module attributes (`@constants`), `@type` / `@opaque`, `defstruct`
4. Public API functions (with `@doc` and `@spec` on public boundaries, contiguous multi-clause heads, and explicit header clauses for default arguments; never interleave `def` and `defp`)
5. Behaviour / OTP callbacks (`@impl true` or `@impl Behaviour` on *every* callback clause)
6. Private helpers (`defp`) grouped at the bottom near the workflow they support

---

## References

- Elixir Official Documentation — [Design-related anti-patterns](https://hexdocs.pm/elixir/design-anti-patterns.html), [Code-related anti-patterns](https://hexdocs.pm/elixir/code-anti-patterns.html) (*Long parameter list*), & [Macro anti-patterns](https://hexdocs.pm/elixir/macro-anti-patterns.html) (*Compile-time dependencies*)
- José Valim — [Mocks and explicit contracts](https://dashbit.co/blog/mocks-and-explicit-contracts) & [Evolving programming languages in the AI era](https://dashbit.co/blog/evolving-ai-era) (on locality)
