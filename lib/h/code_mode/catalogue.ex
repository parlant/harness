defmodule H.CodeMode.Catalogue do
  @moduledoc """
  Fixed, capability-filtered metadata for explicit Code Mode plans.

  Capabilities are underlying tool names, not function IDs or model-facing
  exposure. Missing or malformed capability lists grant nothing. Resolution is
  private-runtime data; search and describe return only JSON-compatible metadata.
  No tool is executed here and no JavaScript await/I/O facade is implied.

  Search revision 1 uses NFKC Unicode case folding, camel-case/identifier
  components, exact IDs/aliases, then weighted lexical matches. Queries are
  limited to 1024 bytes, 32 terms of at most 128 bytes; pages default to 5 and
  cap at 20. Describe accepts at most 20 IDs. There is no fuzzy/regex query DSL.
  """

  @entries [
    %{
      id: "fs.read",
      module: H.Tools.Read,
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
      base: %{},
      aliases: ["wait_signal", "waitSignal", "external wake", "notification"],
      tags: ~w(signal topic event notification wake park timeout wait),
      summary: "Park for an external signal on a topic, with an optional timeout.",
      effect: "signal_wait",
      signature: "signals.wait(arguments: WaitSignalArguments)"
    }
  ]

  @doc "Returns a bounded page of authorized cards in deterministic relevance order."
  @spec search(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def search(query, allowed_names, opts \\ []) do
    with {:ok, normalized, terms} <- query_terms(query),
         {:ok, limit} <- search_limit(opts) do
      matches =
        allowed_entries(allowed_names)
        |> Enum.map(fn entry -> {entry, score(entry, normalized, terms)} end)
        |> Enum.filter(fn {_entry, score} -> score > 0 end)
        |> Enum.sort_by(fn {entry, score} -> {-score, entry.id} end)

      {:ok,
       %{
         "revision" => 1,
         "results" => matches |> Enum.take(limit) |> Enum.map(fn {entry, _} -> card(entry) end),
         "truncated" => length(matches) > limit
       }}
    end
  end

  @doc "Returns complete definitions; unknown and denied IDs have the same error."
  @spec describe(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def describe(ids, allowed_names) when is_list(ids) and length(ids) in 1..20 do
    entries = allowed_entries(allowed_names)

    ids
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn id, {:ok, acc} ->
      case Enum.find(entries, &(&1.id == id)) do
        nil -> {:halt, {:error, "function unavailable"}}
        entry -> {:cont, {:ok, [definition(entry) | acc]}}
      end
    end)
    |> case do
      {:ok, definitions} -> {:ok, %{"revision" => 1, "definitions" => Enum.reverse(definitions)}}
      error -> error
    end
  end

  def describe(_, _), do: {:error, "ids must contain 1..20 function IDs"}

  @doc "Resolves a granted fixed ID for runtime dispatch; never serialize the module."
  @spec resolve(term(), term()) :: {:ok, module(), map()} | {:error, String.t()}
  def resolve(function_id, allowed_names) do
    case Enum.find(allowed_entries(allowed_names), &(&1.id == function_id)) do
      nil -> {:error, "function unavailable"}
      entry -> {:ok, entry.module, entry.base}
    end
  end

  @doc "Returns granted function IDs for the sandbox descriptor builders."
  @spec function_ids(term()) :: [String.t()]
  def function_ids(names), do: Enum.map(allowed_entries(names), & &1.id)

  defp allowed_entries(names) when is_list(names) do
    if valid_names?(names),
      do: Enum.filter(@entries, &(&1.module.name() in names)),
      else: []
  end

  defp allowed_entries(_), do: []

  defp valid_names?([]), do: true
  defp valid_names?([name | rest]) when is_binary(name), do: valid_names?(rest)
  defp valid_names?(_), do: false

  defp query_terms(query) when is_binary(query) and byte_size(query) in 1..1024 do
    if String.valid?(query) do
      normalized = normalize(query)
      terms = tokens(query)

      if terms != [] and length(terms) <= 32 and Enum.all?(terms, &(byte_size(&1) <= 128)),
        do: {:ok, normalized, Enum.uniq(terms)},
        else: {:error, "query must contain 1..32 terms of at most 128 bytes"}
    else
      {:error, "query must be valid UTF-8"}
    end
  end

  defp query_terms(_), do: {:error, "query must be a string of 1..1024 bytes"}

  defp search_limit(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- [:limit] == [] do
      case Keyword.get(opts, :limit, 5) do
        limit when is_integer(limit) and limit in 1..20 -> {:ok, limit}
        _ -> {:error, "limit must be an integer in 1..20"}
      end
    else
      {:error, "unsupported search options"}
    end
  end

  defp search_limit(_), do: {:error, "unsupported search options"}

  defp normalize(text) do
    text
    |> String.normalize(:nfkc)
    |> :string.casefold()
    |> :unicode.characters_to_binary()
    |> String.trim()
  end

  defp tokens(text) do
    text
    |> String.replace(~r/(\p{Ll})(\p{Lu})/u, "\\1 \\2")
    |> normalize()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
  end

  defp score(entry, query, terms) do
    exact =
      cond do
        normalize(entry.id) == query -> 10_000
        Enum.any?(entry.aliases, &(normalize(&1) == query)) -> 5_000
        true -> 0
      end

    exact + overlap(terms, tokens(entry.id), 40) +
      overlap(terms, tokens(Enum.join(entry.aliases, " ")), 20) +
      overlap(terms, entry.tags, 10) + overlap(terms, tokens(entry.summary), 2)
  end

  defp overlap(query, terms, weight), do: Enum.count(query, &(&1 in terms)) * weight

  defp card(entry) do
    %{
      "id" => entry.id,
      "version" => 1,
      "summary" => entry.summary,
      "effects" => [entry.effect],
      "mutating" => entry.module.mutating?(),
      "replay_policy" => Atom.to_string(entry.module.replay()),
      "wait_behavior" => wait_behavior(entry.id)
    }
  end

  defp definition(entry) do
    Map.merge(card(entry), %{
      "signature" => entry.signature,
      "input_schema" => input_schema(entry),
      "aliases" => entry.aliases,
      "tags" => entry.tags,
      "capabilities" => [entry.module.name()],
      "execution" => "explicit_sequential_plan",
      "warnings" => warnings(entry.id)
    })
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
