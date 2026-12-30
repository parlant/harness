defmodule H.CodeMode.Prompt do
  @moduledoc false

  alias H.CodeMode.Catalogue

  @max_bytes 16_384
  @inventory_bytes 4_096
  @directory_bytes 4_096
  @compaction """
  Code Mode inventory is read-only context for this compaction, not an offer to execute tools.
  Preserve relevant contracts, evidence references, pending work and uncertainty in the summary.
  The authorized catalogue and revision are regenerated each model turn; earlier discovery
  is not an authority grant. Namespaces group existing functions, not new connections.
  """
  @inventory_only """
  Code Mode inventory is read-only context for this request; no execution tools are offered.
  The authorized catalogue and revision are regenerated each model turn. Earlier discovery
  is not an authority grant. Namespaces group existing functions, not new connections.
  """
  @core """
  Code Mode runs live async JavaScript tool calls. Use discover for the authorized
  namespaces directory, overview cards, search, contracts, or a non-nested batch.
  Discovery requires no WASM. Use code for composition with the optional WASM runner.
  Source is a JS async function body with input, tools and api. Await tools.call(id, args)
  or a built-in helper such as tools.fs.read({path: input.path}) to perform host I/O
  and receive a live result envelope:
  {function, content, value, truncated, is_error, diagnostic}. Use ordinary loops,
  conditionals and try/catch; tool failures reject with {code, message}. Bash preserves
  its existing is_error/exit_code semantics. Check error and truncation metadata.
  Read value.content is formatted public text, not raw file bytes; extension value is
  null and its public text is in content. Await api(query) for discovery inside code,
  using the same arguments as discover, including op; for example
  await api({op: 'search', query: 'read', include: 1}). api returns the discovery response,
  not a tool-result envelope. Return a JSON value as your answer.
  No Node, network, filesystem, package imports or ambient session data exist inside JS.
  Host capabilities retain the selected execution environment's authority; WASM does
  not confine host effects. Discovery is not authority: current grants are checked at
  dispatch. Namespaces group existing authorized functions; they do not establish
  connections or enable integrations. Only advertised functions are available via tools;
  direct coordinator controls remain available when offered.
  Live waits, where advertised, retain the runner and share the 120-second
  invocation deadline, with at most 32 concurrent calls and 256 total calls.
  Use direct tools for longer, zero-worker parked waits. Describe each adapter
  for its submission ownership or signal consumption contract before using it.
  Truncated evidence is incomplete. A per-file audit needs an explicit manifest and
  rubric; a report is not proof of semantic completeness. Interrupted source is never
  automatically restarted, and live calls are not durable JavaScript continuations.
  This authorized inventory is regenerated for every model turn (including compaction).
  Use its revision and rediscover after changes; no persistent prompt event is required.
  """

  # Inline estimates charge one UTF-8 byte per estimated token, including headings.
  # This is a conservative budgeting approximation, not a tokenizer guarantee.
  # Whole JSON contracts are selected, never sliced into invalid text or JSON.
  def render(scope, opts \\ []) do
    read_only? =
      Keyword.get(opts, :purpose) == :compaction or
        not Keyword.get(opts, :execution_available, true)

    prefix =
      cond do
        Keyword.get(opts, :purpose) == :compaction -> @compaction
        read_only? -> @inventory_only
        true -> @core <> exposure(Keyword.get(opts, :code_mode_exposure, :on))
      end

    with {:ok, snapshot} <- Catalogue.snapshot(scope),
         {:ok, directory} <-
           Catalogue.namespaces(snapshot, limit: 20, max_bytes: @directory_bytes),
         {:ok, overview} <- Catalogue.overview(snapshot, limit: 20, max_bytes: @inventory_bytes) do
      inventory =
        "\nAuthorized catalogue overview (revision included):\n" <>
          JSON.encode!(overview) <>
          "\n" <>
          "Authorized namespace directory (all authorized functions, paginated):\n" <>
          JSON.encode!(directory) <>
          "\n" <>
          continuation(read_only?)

      model_hint =
        if read_only? or "subagent" not in Map.get(scope, :capabilities, []),
          do: "",
          else: Keyword.get(opts, :subagent_model_hint, "")

      base = prefix <> inventory <> model_hint

      if read_only?,
        do: base,
        else:
          base <>
            inline_contracts(snapshot, overview["results"], opts, @max_bytes - byte_size(base))
    else
      {:error, _} ->
        prefix <> "\nAuthorized catalogue unavailable; no inventory is granted by this prompt.\n"
    end
  end

  defp continuation(true) do
    "Directory and card next_cursor values mark continuation; a page is not the full inventory.\n"
  end

  defp continuation(false) do
    "Directory continuation: discover op namespaces with next_cursor as cursor; " <>
      "card continuation: discover op overview. A page is not the full inventory.\n"
  end

  defp exposure(mode) when mode in [:only, "only"] do
    "Exposed mode: only. Prefer discover and code when offered; tools without adapters and partial adapters may remain directly offered.\n"
  end

  defp exposure(_) do
    "Exposed mode: on. Direct tools, when offered, remain suitable for single actions.\n"
  end

  defp inline_contracts(scope, cards, opts, remaining) do
    case Keyword.get(opts, :code_mode_inline_budget, 0) do
      budget when is_integer(budget) and budget > 0 ->
        limit = min(budget, remaining)
        select_contracts(scope, cards, limit)

      _ ->
        ""
    end
  end

  defp select_contracts(_scope, [], _limit), do: ""

  defp select_contracts(scope, cards, limit) do
    header =
      "\nSelected complete contracts (approximate budget: one UTF-8 byte per estimated token):\n"

    ids = Enum.map(cards, & &1["id"])

    case Catalogue.describe(ids, scope) do
      {:ok, %{"definitions" => definitions}} ->
        fit_contracts(definitions, header, limit)

      {:error, _} ->
        ""
    end
  end

  defp fit_contracts(definitions, header, limit) do
    definitions
    |> Enum.reduce({[], limit - byte_size(header)}, fn definition, {acc, remaining} ->
      contract = JSON.encode!(definition) <> "\n"
      bytes = byte_size(contract)

      if bytes <= remaining,
        do: {[contract | acc], remaining - bytes},
        else: {acc, remaining}
    end)
    |> case do
      {[], _} -> ""
      {contracts, _} -> header <> Enum.join(Enum.reverse(contracts))
    end
  end
end
