# Elixir Control Flow, Pattern Matching & Readability

Elixir code reads best when data transformations flow top-to-bottom in small, declarative steps and failure modes stay explicit at the call site. Deeply nested `case`/`if` pyramids, boolean conditions stuffed into `with`, and anonymous functions inside pipes force the reader to simulate control flow mentally instead of scanning clear function heads and tagged tuples.

---

## 1. Keep `with` clauses tagged and `else` blocks minimal

A `with` expression should chain steps that return consistent tagged tuples (`:ok`, `{:ok, value}`, `{:error, reason}`). Avoid matching bare booleans (`true <- ...`) inside `with` combined with a catch-all `else` block: when a second boolean check is added later, `false ->` silently conflates distinct errors, and `_ ->` masks unexpected return shapes.

### Bad

```elixir
with true <- session != nil and session.status != "archived",
     {:ok, args} <- Jason.decode(json),
     true <- is_map(args),
     {:ok, result} <- HTTP.call(server, tool, args) do
  {:ok, result}
else
  false -> {:error, "invalid session or tool arguments"}
  {:error, %Jason.DecodeError{}} -> {:error, "invalid JSON"}
  _ -> {:error, "call failed"}
end
```

### Good

Wrap bare checks into small private helpers with descriptive `{:error, reason}` tags so `with` often needs **no `else` block at all**:

```elixir
with :ok <- ensure_active_session(session),
     {:ok, args} <- decode_json_object(json),
     {:ok, result} <- HTTP.call(server, tool, args) do
  {:ok, result}
end

defp ensure_active_session(%{status: status}) when status != "archived", do: :ok
defp ensure_active_session(_), do: {:error, :session_archived}

defp decode_json_object(json) do
  case Jason.decode(json) do
    {:ok, map} when is_map(map) -> {:ok, map}
    {:ok, _other} -> {:error, :expected_json_object}
    {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
  end
end
```

---

## 2. Prefer function-head pattern matching over nested conditionals

When a function branches immediately on the shape or status of its arguments, match in function clauses with guards rather than nesting `if` and `case` three levels deep. Keep all clauses of the same function/arity contiguous.

### Bad

```elixir
defp transition(servers, op, id, fields) do
  if op == :add do
    if Map.has_key?(servers, id) do
      {:error, "already exists"}
    else
      {:ok, Map.put(servers, id, fields)}
    end
  else
    case Map.fetch(servers, id) do
      {:ok, current} ->
        if op == :modify,
          do: {:ok, Map.put(servers, id, Map.merge(current, fields))},
          else: {:ok, Map.delete(servers, id)}

      :error ->
        {:error, "not found"}
    end
  end
end
```

### Good

```elixir
defp transition(servers, :add, id, fields) when is_map_key(servers, id),
  do: {:error, "server already exists in this scope"}

defp transition(servers, :add, id, fields),
  do: {:ok, Map.put(servers, id, fields)}

defp transition(servers, :modify, id, fields) when is_map_key(servers, id),
  do: {:ok, Map.update!(servers, id, &Map.merge(&1, fields))}

defp transition(servers, :remove, id, _fields) when is_map_key(servers, id),
  do: {:ok, Map.delete(servers, id)}

defp transition(_servers, op, _id, _fields) when op in [:modify, :remove],
  do: {:error, "server not found in this scope"}
```

*(Remember: `%{}` in a pattern matches **any** map. Use `when map_size(map) == 0` or `map == %{}` when checking for an empty map.)*

---

## 3. Pipe hygiene: start with data, avoid anonymous `then/2` chains, and don't pipe into `case`

Pipes (`|>`) highlight a linear transformation of a value. Avoid single-step pipes (`x |> foo()`), avoid piping `{:ok, _} | {:error, _}` tuples into functions that have to unwrap them, avoid piping into `case`, and replace multi-line `|> then(fn acc -> if ..., else: ... end)` chains with small named `maybe_*` helpers. Also avoid `acc ++ [item]` inside reductions ($O(N^2)$ copying); prepend `[item | acc]` and `Enum.reverse/1` or use `Enum.map_reduce/3`.

### Bad

```elixir
blocks =
  []
  |> then(fn acc ->
    if is_binary(thinking) and thinking != "",
      do: acc ++ [%{"type" => "thinking", "text" => thinking}],
      else: acc
  end)
  |> then(fn acc ->
    if is_binary(text) and text != "",
      do: acc ++ [%{"type" => "text", "text" => text}],
      else: acc
  end)

cwd
|> walk_ancestors(stop_dir, env, 0, [])
|> case do
  [] -> nil
  parts -> Enum.join(parts, "\n\n")
end
```

### Good

```elixir
blocks =
  []
  |> maybe_prepend_block("text", text)
  |> maybe_prepend_block("thinking", thinking)

case walk_ancestors(cwd, stop_dir, env, 0, []) do
  [] -> nil
  parts -> Enum.join(parts, "\n\n")
end

defp maybe_prepend_block(acc, type, text) when is_binary(text) and text != "",
  do: [%{"type" => type, "text" => text} | acc]

defp maybe_prepend_block(acc, _type, _text), do: acc
```

---

## 4. Strict booleans & idiomatic naming

- Use `and`, `or`, `not` when operands are strictly booleans; reserve `&&`, `||`, `!` for `nil`/truthy fallback expressions — and never use `&&` where `||` or `if` could misbehave on legitimate `false` values.
- Predicate functions end with `?` (`root_session?/1`, `valid_id?/1`) and **never** start with `is_`. Prefix `is_` is reserved for guard-safe macros/functions (`is_session_id/1`).
- Raising functions end with `!` (`Storage.open!/2`) and mirror a non-bang `{:ok, _} | {:error, _}` counterpart.

### Bad

```elixir
def is_root_session(entry), do: Map.get(entry, :parent) == nil

def lookup(validated, opts) do
  case Map.get(validated, :session_id) && Catalog.get_session(validated.session_id, opts) do
    {:ok, entry} -> entry
    _ -> nil
  end
end
```

### Good

```elixir
def root_session?(entry) when is_map(entry), do: is_nil(Map.get(entry, :parent))

def lookup(%{session_id: sid}, opts) when is_binary(sid) do
  case Catalog.get_session(sid, opts) do
    {:ok, entry} -> entry
    {:error, :not_found} -> nil
  end
end

def lookup(_validated, _opts), do: nil
```

---

## References

- Elixir Official Documentation — [Code-related anti-patterns](https://hexdocs.pm/elixir/code-anti-patterns.html) & [Naming conventions](https://hexdocs.pm/elixir/naming-conventions.html)
- José Valim — [Writing assertive code with Elixir](https://dashbit.co/blog/writing-assertive-code-with-elixir)
- Chris Keathley — [Good and Bad Elixir](https://keathley.io/blog/good-and-bad-elixir.html)
- Credo / Lexmag — [Elixir Style Guide](https://github.com/lexmag/elixir-style-guide)
