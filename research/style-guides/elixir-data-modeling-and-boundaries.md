# Elixir Data Modeling & Boundary Validation

A common source of defensive clutter in growing Elixir applications is letting raw external maps (JSON payloads, query parameters, untrusted disk files) leak deep into domain and UI layers. Every downstream function then hedges with `map[:key] || map["key"]`, `to_string(...)`, and `rescue _`, obscuring the real domain model and hiding bugs.

Parse and normalize external data **once at the boundary** into structs or canonically keyed maps, and write assertive code inside the boundary.

---

## 1. Normalize keys once at the boundary — never probe both atom and string keys internally

Probing `data["model"] || data[:model]` throughout internal modules violates assertive map access, fails when a legitimate boolean value is `false`, and leaves readers unsure what shape a map actually has.

- **External / untrusted input & durable JSON documents** (`H.Document`, wire payloads, `Jason.decode/1`): validate at the boundary (e.g. `H.Schema` / `H.Daemon.Validation`) without calling `String.to_atom/1` on input, and convert into a canonical internal struct or documented map contract.
- **Internal domain structs & state** (`%H.Task{}`, `%H.Entry{}`, `%H.Session.Server.State{}`): access required fields assertively via `struct.field` or pattern matching (`%Task{status: status}`), and optional map keys via `Map.fetch/2` or `Map.get/3`. Never use bracket access (`struct[:field]`) on structs.

### Bad

```elixir
# Deep inside a coordinator or LiveView event handler:
def current_model(agent, receipt) do
  cid = to_string(receipt[:conversation_id] || receipt["conversation_id"] || "1")
  model = Map.get(agent, "model") || Map.get(agent, :model)
  {cid, model}
end
```

### Good

```elixir
# Normalized at the boundary (e.g. H.Daemon.Validation / HWeb.Backend):
defmodule H.CommandReceipt do
  @enforce_keys [:submission_id, :conversation_id, :status, :seq]
  defstruct [:submission_id, :conversation_id, :status, :seq]
end

# Inside domain/UI code: assertive dot/pattern access, zero dual-key guessing
def current_model(%{"model" => model}, %H.CommandReceipt{conversation_id: cid}) do
  {Integer.to_string(cid), model}
end
```

---

## 2. Centralize boundary casting, validation, and JSON serialization in `H.Schema` — never duplicate `fetch_field` / `put_if_present` helpers

Telling modules to "normalize at the boundary" without providing shared casting and serialization primitives causes a second anti-pattern: every boundary module (`H.Daemon.Validation`, `H.Catalog`, `H.Submission`, `H.Tools.*`, `HWeb.Backend.HTTP`, `HWeb.CatalogState`, extensions) invents its own private `fetch_field/3`, `param_get/3`, `fetch_arg/3`, `put_if_present/3`, `stringify_json/1`, and `normalize_*` plumbing.

Just as `Ecto.Schema` / `Ecto.Changeset` / `Ecto.Type` unify casting, validation, struct projection, and dumping in database-backed apps, `H` centralizes declarative boundary casting, validation, and pure-data JSON serialization in **`H.Schema`** (dependency-free, zero `String.to_atom/1` on untrusted keys):

- **Strict untrusted input casting (`H.Schema.validate_map/2` & `H.Schema.cast_struct/3`):** Declare field specs (`{key, type, opts}` supporting `:required`, `:default`, `:nullable`, `:blank_as_nil`, `:cast`, plus composable types like `:title`, `:query_bool`, `:coerced_string`, `{:int, min: ..., max: ...}`, `{:enum, ...}`, `{:custom, fun}`) and receive uniform `{:ok, map_or_struct} | {:error, reason}` outcomes instead of writing bespoke `Map.fetch` / `cond` ladders per endpoint or command.
- **Tolerant boundary projection (`H.Schema.extract_fields/2` & `H.Schema.fetch_field/2`):** When projecting already-authenticated wire responses, persisted storage records, or public in-VM/JSON dual-caller maps into canonical atom-keyed maps/structs, use `H.Schema.extract_fields/2` (preserving explicit `nil` and `false` values while omitting absent keys unless defaulted) or `H.Schema.fetch_field/2` — never re-implement private `fetch_field` / `fetch_arg` / `field` / `put_if_key_present` helpers in individual modules.
- **Uniform JSON-safe serialization (`H.Schema.to_json_map/2`):** Convert structs and atom-keyed domain records into string-keyed JSON maps (automatically redacting `%H.Credentials.Redacted{}` and optionally dropping `nil` optional keys) through one shared serializer instead of ad-hoc `stringify_json` / `Map.from_struct` chains.

### Bad

```elixir
# Repeated across 15+ boundary, tool, web-client, and extension modules:
defp fetch_field(map, str_key, atom_key) do
  case Map.fetch(map, str_key) do
    {:ok, val} -> val
    :error -> Map.get(map, atom_key)
  end
end

defp put_if_key_present(acc, raw, str_key, atom_key) do
  case Map.fetch(raw, str_key) do
    {:ok, val} -> Map.put(acc, atom_key, val)
    :error -> acc
  end
end

defp normalize_receipt(r) do
  %{}
  |> put_if_key_present(r, "version", :version)
  |> put_if_key_present(r, "request_id", :request_id)
  |> put_if_key_present(r, "seq", :seq)
  |> put_if_key_present(r, "status", :status)
end
```

### Good

```elixir
# Declarative strict casting into a struct or atom-keyed map via H.Schema:
@create_specs [
  {:session_id, :session_id, blank_as_nil: true},
  {:cwd, :abs_path, required: true},
  {:title, :title, nullable: true},
  {:tags, :session_tags}
]

{:ok, params} = H.Schema.validate_map(raw_params, @create_specs)
{:ok, config} = H.Schema.cast_struct(H.RemoteAgent.Config, raw_params, @config_specs)

# Declarative wire/storage projection without per-module helper boilerplate:
@receipt_keys [:version, :request_id, :seq, :status, :title, {:reason, omit_nil: true}]

defp normalize_receipt(raw), do: H.Schema.extract_fields(raw, @receipt_keys)
```

---

## 3. Use structs for fixed-shape domain concepts (and keep them under 32 fields)

When a map always carries the same known set of keys (like a staged commit batch, a worker launch specification, or a command receipt), define a `defstruct` with `@enforce_keys` and `@type t`. The compiler will catch typos and missing keys at compile time instead of producing `nil` at runtime.

Keep structs under **32 fields** (in BEAM/OTP, flatmaps transition to hashmaps above 32 keys, and >30 fields is a strong signal that sub-concepts want nested structs).

### Bad

```elixir
# Hand-assembling the same 7-key map across 25 call sites:
staged = %{
  raw_item: raw_item,
  writes: writes,
  conv_events: %{cid => events},
  submissions: [sub],
  effects: effects,
  reply_from: from,
  receipt: receipt
}
```

### Good

```elixir
defmodule H.Session.Server.StagedBatch do
  @enforce_keys [:raw_item]
  defstruct raw_item: nil,
            writes: [],
            conv_events: %{},
            submissions: [],
            effects: [],
            reply_from: nil,
            receipt: nil
end

# Call sites specify only what differs from defaults, with compile-time field checking:
%StagedBatch{
  raw_item: raw_item,
  writes: writes,
  conv_events: %{cid => events},
  submissions: [sub],
  effects: effects,
  reply_from: from,
  receipt: receipt
}
```

---

## 4. Replace boolean parameters and option-driven return shapes with explicit domain types

Positional boolean arguments (`stage_fork(from, cid, req_id, fp, args, state, true)`) and options that change a function's return type (`list_sessions(opts)` returning `[map()]` vs `{:ok, map()}` depending on a flag) hurt call-site readability and force callers to branch defensively.

### Bad

```elixir
# Opaque boolean at the call site: what does `true` mean?
stage_fork(from, cid, req_id, fp, args, state, true)
submit_message(socket, text, false, request_id)
```

### Good

```elixir
# Self-documenting atoms or dedicated entry points:
stage_fork(from, cid, req_id, fp, args, state, :fork_and_submit)
stage_fork(from, cid, req_id, fp, args, state, :fork_only)

submit_message(socket, text, :follow_up, request_id)
submit_message(socket, text, :steer, request_id)
```

---

## 5. Keep durable records pure data — no runtime handles or secrets

In `H`, domain records (`H.Entry`, `H.Task`, `H.Submission`, `H.Document`, `H.Catalog` summaries) cross WAL/snapshot persistence and wire boundaries.

- **Never** store PIDs, monitor refs, ports, anonymous functions, ETS tids, or resolved API keys/tokens inside durable records or client payloads.
- Track live runtime handles (`worker_pid`, `monitor_ref`, `timer_ref`) in transient process state (`H.Session.Server.State`), indexed by durable integer/string IDs (`task_id`, `attempt_id`).

---

## References

- Elixir Official Documentation — [Design-related anti-patterns](https://hexdocs.pm/elixir/design-anti-patterns.html) (*Boolean obsession*, *Primitive obsession*, *Alternative return types*) & [Code-related anti-patterns](https://hexdocs.pm/elixir/code-anti-patterns.html) (*Non-assertive map access*, *Dynamic atom creation*, *Structs with 32 fields or more*)
- José Valim — [Writing assertive code with Elixir](https://dashbit.co/blog/writing-assertive-code-with-elixir)
