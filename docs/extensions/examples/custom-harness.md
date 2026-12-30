# Build your own harness profile

Use this when Coding's instruction discovery and toolset do not fit. A *harness profile* chooses initial agent settings and installed tool modules; the coordinator still owns the model loop, history, tools, retries and recovery. It is not a replacement for the inference transport or the session runtime.

Copy [the extension template](../../../examples/extension_template/README.md), keeping its Mix project and build task. Change `extension.json` to:

```json
{"id":"example.review.v1","api_version":1,"module":"Elixir.Example.Review"}
```

Replace `lib/greeting.ex` with `lib/review.ex`:

```elixir
defmodule Example.Review do
  @behaviour H.Extension

  @impl true
  def configure(%{} = settings, _context) when map_size(settings) == 0,
    do: {:ok, %{harnesses: [Example.Review.Profile]}}

  def configure(_, _), do: {:error, :invalid_settings}

  defmodule Profile do
    @behaviour H.Harness

    @impl true
    def id, do: "example.review.v1"
    @impl true
    def descriptor,
      do: %{id: id(), name: "Review", description: "Read-only review assistant"}

    @impl true
    def tools(_opts), do: [H.Tools.Read, H.Tools.SearchHistory]

    @impl true
    def bootstrap_agent(_env, overrides, _opts) do
      # An explicit [] intentionally disables all tools.
      defaults = %{
        "instructions" => "Review the supplied code. Do not edit files or run shell commands.",
        "tools" => Enum.map(tools([]), & &1.name())
      }

      agent = Enum.reduce([{"instructions", :instructions}, {"tools", :tools}], defaults, fn {key, atom}, acc ->
        if Map.has_key?(overrides, key) or Map.has_key?(overrides, atom),
          do: Map.delete(acc, key), else: acc
      end)

      {:ok, Map.merge(agent, overrides)}
    end
  end
end
```

Use a trusted checkout and the daemon's matching Elixir/OTP versions. Set `H_SOURCE=/absolute/path/to/h-source` to matching H source; the copied template's default relative dependency path otherwise points two directories above your extension. Rename the Mix app/module and replace `test/greeting_test.exs` with tests for `Example.Review` (including default and empty tool selections); the original Greeting module was removed.

From the copied directory run `mix deps.get`, `mix format`, `mix compile --warnings-as-errors`, `mix test --no-start`, then `mix extension.build /absolute/path/to/new-install-dir` (the template build task's default output name is `greeting`; rename it or provide a path). Register that built directory under `<data_dir>/extensions.json` as in [the Coding-tool recipe](coding-tool.md). Restart, check `GET /api/v1/harnesses`, and create a session with `"harness_id":"example.review.v1"` and an absolute `cwd`. You can select this profile with the client harness picker. Use a disposable workspace and fake provider to test the profile without a paid request.

This review profile *offers* only read/history tools by default; it is **not a filesystem sandbox or a permission boundary**. It delegates no Coding bootstrapping, so it does not discover `AGENTS.md`. Explicit `overrides` can select only registered tools, not install another tool or change the profile. For a profile that adds its own tool, implement `H.Tool` as in [Coding + note](coding-tool.md) and list that module in `tools/1`; for mutations mark replay unsafe as appropriate. For instructions derived from a workspace, use the bound `H.ExecutionEnv` rather than direct `File` reads. `prepare_context/2` and `project_response/2` are optional advanced callbacks with different failure semantics; read [the harness contract](../harness.md) before adding them. If you truly need to replace the entire agent loop, see [external backends](../external-integrations.md#alternate-backends), not this profile API.
