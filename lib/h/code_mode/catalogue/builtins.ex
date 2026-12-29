defmodule H.CodeMode.Catalogue.Builtins do
  @moduledoc false

  @entries [
    %{
      id: "fs.read",
      module: H.Tools.Read,
      name: "read",
      base: %{},
      aliases: ["read", "readFile", "open file", "view file"],
      tags: ~w(file filesystem text image inspect contents),
      summary: "Read text lines or an image through the granted execution environment.",
      effect: "filesystem_read",
      signature: "fs.read(arguments: ReadArguments)"
    },
    %{
      id: "fs.write",
      module: H.Tools.Write,
      name: "write",
      base: %{},
      aliases: ["write", "writeFile", "save file", "create file"],
      tags: ~w(file filesystem content overwrite save create),
      summary: "Write a file atomically, creating parent directories as needed.",
      effect: "filesystem_write",
      signature: "fs.write(arguments: WriteArguments)"
    },
    %{
      id: "fs.edit",
      module: H.Tools.Edit,
      name: "edit",
      base: %{},
      aliases: ["edit", "replace text", "patch file"],
      tags: ~w(file filesystem replacement patch modify change),
      summary: "Apply exact, unique, non-overlapping text replacements in a file.",
      effect: "filesystem_write",
      signature: "fs.edit(arguments: EditArguments)"
    },
    %{
      id: "exec.bash",
      module: H.Tools.Bash,
      name: "bash",
      base: %{},
      aliases: ["bash", "shell", "run command", "terminal"],
      tags: ~w(exec shell command process script terminal build test),
      summary: "Run a shell command in the granted execution environment; unsafe to replay.",
      effect: "external_process",
      signature: "exec.bash(arguments: BashArguments)"
    },
    %{
      id: "history.search",
      module: H.Tools.SearchHistory,
      name: "search_history",
      base: %{},
      aliases: ["search_history", "searchHistory", "prior messages", "earlier conversation"],
      tags:
        ~w(history conversation transcript messages previous earlier compaction reset substring),
      summary: "Search visible raw conversation history by case-insensitive substring.",
      effect: "history_read",
      signature: "history.search(arguments: SearchHistoryArguments)"
    },
    %{
      id: "agents.wait",
      module: H.Tools.Subagent,
      name: "subagent",
      base: %{"mode" => "wait", "read_only" => true},
      aliases: ["subagent", "delegate", "ask child", "wait for agent"],
      tags: ~w(agent child delegation task answer spawn readonly wait),
      summary:
        "Spawn a new read-only child and await its answer; coordinator-managed, unsafe to replay.",
      effect: "child_submission",
      signature: "agents.wait(arguments: SubagentWaitArguments)"
    },
    %{
      id: "signals.wait",
      module: H.Tools.WaitSignal,
      name: "wait_signal",
      base: %{},
      aliases: ["wait_signal", "waitSignal", "external wake", "notification"],
      tags: ~w(signal topic event notification wake park timeout wait),
      summary: "Park for an external signal on a topic, with an optional timeout.",
      effect: "signal_wait",
      signature: "signals.wait(arguments: WaitSignalArguments)"
    }
  ]

  def entries, do: @entries

  def definition(entry) do
    Map.merge(card(entry), %{
      "signature" => entry.signature,
      "input_schema" => input_schema(entry),
      "aliases" => entry.aliases,
      "tags" => entry.tags,
      "capabilities" => [entry.name],
      "execution" => "explicit_sequential_plan",
      "warnings" => warnings(entry.id),
      "description" => entry.module.description()
    })
  end

  defp card(entry) do
    %{
      "id" => entry.id,
      "version" => Map.get(entry, :version, 1),
      "summary" => entry.summary,
      "effects" => [entry.effect],
      "mutating" => entry.module.mutating?(),
      "replay_policy" => Atom.to_string(entry.module.replay()),
      "wait_behavior" => wait_behavior(entry.id)
    }
  end

  defp input_schema(%{id: "agents.wait", module: module}) do
    module.parameters_schema()
    |> put_in(["properties", "mode", "enum"], ["wait"])
    |> put_in(
      ["properties", "mode", "description"],
      "Fixed to wait: spawn a new child and await its answer."
    )
    |> put_in(["properties", "mode", "default"], "wait")
    |> put_in(["properties", "prompt", "minLength"], 1)
    |> put_in(["properties", "read_only", "const"], true)
    |> put_in(["properties", "read_only", "default"], true)
    |> put_in(
      ["properties", "read_only", "description"],
      "Fixed to true for initial Code Mode child spawns."
    )
    |> update_in(["properties"], &Map.drop(&1, ["session_id", "request_id"]))
    |> Map.put("required", ["prompt"])
  end

  defp input_schema(entry), do: entry.module.parameters_schema()

  defp wait_behavior(id) when id in ["agents.wait", "signals.wait"], do: "coordinator_managed"
  defp wait_behavior(_), do: "bounded_call"

  defp warnings("fs." <> _),
    do: ["Delegated environment access; cwd is not filesystem confinement."]

  defp warnings("exec.bash"),
    do: ["Shell effects use delegated environment access, not sandbox confinement."]

  defp warnings("agents.wait"),
    do: [
      "Initial Code Mode defaults are fixed: mode wait, read_only true, new child only; session_id and request_id are forbidden.",
      "model, thinking, title and cwd remain available. cwd delegates host environment authority; it is not filesystem confinement.",
      "Parent policy ceilings must be enforced at dispatch; discovery does not grant child authority."
    ]

  defp warnings(_), do: []
end
