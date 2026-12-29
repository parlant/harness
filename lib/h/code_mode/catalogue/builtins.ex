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
    }
  ]

  def entries, do: @entries

  def definition(entry) do
    Map.merge(card(entry), %{
      "signature" => entry.signature,
      "input_schema" => entry.module.parameters_schema(),
      "aliases" => entry.aliases,
      "tags" => entry.tags,
      "capabilities" => [entry.name],
      "execution" => "async_host_call",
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
      "wait_behavior" => "bounded_call"
    }
  end

  defp warnings("fs." <> _),
    do: ["Delegated environment access; cwd is not filesystem confinement."]

  defp warnings("exec.bash"),
    do: ["Shell effects use delegated environment access, not sandbox confinement."]

  defp warnings(_), do: []
end
