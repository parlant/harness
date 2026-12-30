# Add one tool to a Coding-derived harness

Use this when you want Coding's existing tools and `AGENTS.md` discovery **plus** one tool. This installs a *new* profile, `example.coding-notes.v1`; it does not change `coding` for anyone else.

Copy [the extension template](../../../examples/extension_template/README.md) to your own checkout. Keep its `mix.exs`, `.formatter.exs`, `lib/mix/tasks/extension.build.ex`, and test helper. Change the manifest to `{"id":"example.coding-notes.v1","api_version":1,"module":"Elixir.Example.CodingNotes"}`, replace `lib/greeting.ex` with the following `lib/coding_notes.ex`, and update the build task's default output directory (or pass an explicit, new output path).

```elixir
defmodule Example.CodingNotes do
  @behaviour H.Extension

  @impl true
  def configure(%{} = settings, _context) when map_size(settings) == 0,
    do: {:ok, %{harnesses: [Example.CodingNotes.Profile]}}

  def configure(_, _), do: {:error, :invalid_settings}

  defmodule Note do
    @behaviour H.Tool

    @impl true
    def name, do: "workspace_note"
    @impl true
    def description, do: "Read the bounded PROJECT_NOTE.txt in this workspace."
    @impl true
    def parameters_schema,
      do: %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

    @impl true
    def mutating?, do: false
    @impl true
    def replay, do: :safe

    @impl true
    def execute(_args, %{env: env}) do
      path = Path.join(H.ExecutionEnv.cwd(env), "PROJECT_NOTE.txt")

      case H.ExecutionEnv.read_file_bytes(env, path, max_bytes: 4096) do
        {:ok, bytes} ->
          text = if String.valid?(bytes), do: bytes, else: String.replace_invalid(bytes)
          {:ok, %{content: [%{"type" => "text", "text" => text}],
                  details: %{}, is_error: false, diagnostic: nil}}

        {:error, _reason} ->
          {:ok, %{content: [%{"type" => "text", "text" => "No readable PROJECT_NOTE.txt (4 KiB maximum)."}],
                  details: %{}, is_error: true, diagnostic: "note_unavailable"}}
      end
    end
  end

  defmodule Profile do
    @behaviour H.Harness

    @impl true
    def id, do: "example.coding-notes.v1"
    @impl true
    def descriptor,
      do: %{id: id(), name: "Coding + note", description: "Coding with one workspace note tool"}

    @impl true
    def tools(opts), do: H.Harness.Coding.tools(opts) ++ [Example.CodingNotes.Note]

    @impl true
    def bootstrap_agent(env, overrides, opts) do
      with {:ok, agent} <- H.Harness.Coding.bootstrap_agent(env, overrides, opts) do
        # Do not override an explicit list (including []).
        if Map.get(overrides, "tools", Map.get(overrides, :tools)) != nil do
          {:ok, agent}
        else
          {:ok, Map.update!(agent, "tools", &(&1 ++ [Example.CodingNotes.Note.name()]))}
        end
      end
    end
  end
end
```

Run these commands only in an extension checkout you trust. Set `H_SOURCE=/absolute/path/to/h-source` to the source matching your daemon (the template's default `../..` works only in its original location). Rename the Mix app/module and replace `test/greeting_test.exs` with tests for this profile and tool; its Greeting references no longer exist. Use the daemon's Elixir/OTP versions.

Run `mix deps.get`, `mix format`, `mix compile --warnings-as-errors`, `mix test --no-start`, then `mix extension.build /absolute/path/to/new-install-dir` in the copied extension. Add its **built directory** to `<data_dir>/extensions.json`:

```json
{"version":1,"extensions":[{"path":"/absolute/path/to/new-install-dir"}]}
```

After restarting the daemon, verify `GET /api/v1/harnesses` lists `example.coding-notes.v1`. Create a new session with `"harness_id":"example.coding-notes.v1"` and an absolute `cwd`; or select the profile in a client. In a disposable workspace create `PROJECT_NOTE.txt` and inspect the tool selection in a session snapshot. Test `Note.execute/2` with a disposable `H.ExecutionEnv.Host.new(cwd)` and no model calls. The tool reads through the bound execution environment, including on remote environments, and returns a bounded result. `:safe` means a read may be repeated after interruption; `mutating?/0` independently controls workspace leasing. If the extension is removed, execution under that recorded profile becomes unavailable instead of silently switching back to Coding. The note's filename is fixed, but Host follows normal filesystem access, including symlinks; this example does not establish workspace confinement.

For a tool with writes or external effects, use `replay: :unsafe` and document the effect's cancellation and recovery policy. Do not copy host `File` calls into a tool. See [the tool and profile contracts](../harness.md) and [daemon packaging](../daemon.md).
