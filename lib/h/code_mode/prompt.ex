defmodule H.CodeMode.Prompt do
  @moduledoc false

  alias H.CodeMode.Catalogue

  @max_bytes 16_384
  @inventory_bytes 6_144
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
  Code Mode uses explicit prepare → execute → reduce, not live tool calls from JavaScript.
  Use discover for authorized overview, namespace cards, search, describe contracts, or a
  non-nested batch. Discovery requires no WASM. Use code for explicit composition; code
  preparation/reduction requires the optional WASM runner. h.call(id, args, label) builds
  descriptors only; it performs no host call. Return h.plan(operations,
  {on_error: 'stop', reduce: 'return results;'}) to execute up to 64 operations sequentially
  through normal approvals and leases. Source is a JS async function body with input;
  reducer receives input and results. No Node, network, filesystem, package imports or
  ambient session data exist inside JS. Host capabilities retain the selected execution
  environment's authority; WASM does not confine host effects. Discovery is not authority:
  current grants are checked at dispatch. Namespaces group existing authorized functions;
  they do not establish connections or enable integrations.
  Results reference committed evidence; truncated evidence is incomplete. A per-file audit
  needs an explicit manifest and rubric; a report is not proof of semantic completeness.
  Interrupted source is never automatically restarted.
  This authorized inventory is regenerated for every model turn (including compaction).
  Use its revision and rediscover after changes; no persistent prompt event is required.
  """

  # Contract bytes are conservatively estimated at four UTF-8 bytes per token.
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

    case Catalogue.overview(scope, limit: 20, max_bytes: @inventory_bytes) do
      {:ok, overview} ->
        inventory =
          "\nAuthorized catalogue overview (revision included):\n" <>
            JSON.encode!(overview) <> "\n" <> namespaces(overview)

        base = prefix <> inventory

        if read_only?,
          do: base,
          else:
            base <>
              inline_contracts(scope, overview["results"], opts, @max_bytes - byte_size(base))

      {:error, _} ->
        prefix <> "\nAuthorized catalogue unavailable; no inventory is granted by this prompt.\n"
    end
  end

  defp namespaces(%{"results" => cards}) do
    names = cards |> Enum.map(&hd(String.split(&1["id"], "."))) |> Enum.uniq() |> Enum.sort()
    "Namespaces on this page: " <> JSON.encode!(names) <> "\n"
  end

  defp exposure(mode) when mode in [:only, "only"] do
    "Exposed mode: only. Prefer discover and code when offered; tools without Code Mode adapters may remain directly offered.\n"
  end

  defp exposure(_) do
    "Exposed mode: on. Direct tools, when offered, remain suitable for single actions.\n"
  end

  defp inline_contracts(scope, cards, opts, remaining) do
    case Keyword.get(opts, :code_mode_inline_budget, 0) do
      budget when is_integer(budget) and budget > 0 ->
        limit = min(budget * 4, remaining)
        select_contracts(scope, cards, limit)

      _ ->
        ""
    end
  end

  defp select_contracts(_scope, [], _limit), do: ""

  defp select_contracts(scope, cards, limit) do
    header = "\nSelected complete contracts (estimated token budget, four bytes/token):\n"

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
