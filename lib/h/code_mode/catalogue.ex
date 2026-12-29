defmodule H.CodeMode.Catalogue do
  @moduledoc """
  Capability-filtered Code Mode contracts, with bounded discovery and stable fingerprints.

  A list of tool names retains the seven built-in bindings. A host-derived scope
  `%{capabilities: names, tools: %{name => module}}` instead uses the current tool
  map authoritatively. Registered trusted `H.Tool` extensions opt in with an exact
  `code_mode/0` metadata map (`:id`, `:summary`, `:aliases`, `:tags`, `:version`).
  Neither submitted arguments nor a process registry can grant authority.

  Discovery calls metadata callbacks, never `execute/2`. Malformed or colliding
  extension contracts fail closed. Unknown and denied IDs are indistinguishable.
  Results contain plain public data only; `resolve/2` alone returns runtime modules.

  Pages contain whole cards/definitions, a public-contract digest `revision`,
  `truncated`, and an opaque `next_cursor` bound to the revision and request.
  Cursors are data, not authority. Defaults are 5 cards (20 definitions) and
  65,536 encoded JSON bytes; limits cap at 20 items and 131,072 bytes. An item
  that cannot fit returns an explicit error, never a partial schema. Batch shares
  a total byte budget and returns an explicit continuation index when truncated.
  """

  alias H.CodeMode.Catalogue.{Page, Ranker, Snapshot}

  @card_fields ~w(id version summary effects mutating replay_policy wait_behavior)
  @page_opts [:limit, :cursor, :max_bytes]

  @doc """
  Validates one ephemeral immutable catalogue for reuse within a preparation/request.

  Pass the returned value as scope to catalogue operations to avoid repeated
  metadata callbacks. Never persist it (it contains runtime module bindings), and
  rebuild from current host scope at each dispatch authorization boundary.
  """
  @spec snapshot(term()) :: {:ok, struct()} | {:error, String.t()}
  def snapshot(scope), do: Snapshot.build(scope)

  @doc "Searches only the authorized corpus; supports limit, namespace, cursor and max_bytes."
  @spec search(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def search(query, scope, opts \\ []) do
    with {:ok, query} <- Ranker.query(query),
         {:ok, opts} <- Page.options(opts, [:namespace | @page_opts]),
         {:ok, snapshot} <- Snapshot.build(scope) do
      search_snapshot(query, snapshot, opts)
    end
  end

  @doc "Lists authorized function cards in deterministic ID order."
  @spec overview(term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def overview(scope, opts \\ []) do
    with {:ok, opts} <- Page.options(opts, @page_opts),
         {:ok, snapshot} <- Snapshot.build(scope) do
      cards = Enum.map(snapshot.records, &Map.take(&1.definition, @card_fields))
      Page.render(cards, "results", snapshot.revision, ["overview"], opts)
    end
  end

  @doc "Lists authorized cards in one exact namespace; unknown and denied namespaces are empty."
  @spec namespace(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def namespace(name, scope, opts \\ []) do
    with :ok <- namespace_valid(name),
         {:ok, opts} <- Page.options(opts, @page_opts),
         {:ok, snapshot} <- Snapshot.build(scope) do
      cards =
        snapshot.records |> in_namespace(name) |> Enum.map(&Map.take(&1.definition, @card_fields))

      Page.render(cards, "results", snapshot.revision, ["namespace", name], opts)
    end
  end

  @doc "Describes 1..20 IDs, paging whole definitions with explicit continuation when bounded."
  @spec describe(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def describe(ids, scope, opts \\ []) do
    with :ok <- ids_valid(ids),
         {:ok, opts} <- Page.options(opts, @page_opts, 20),
         {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, definitions} <- requested_definitions(Enum.uniq(ids), snapshot) do
      Page.render(
        definitions,
        "definitions",
        snapshot.revision,
        ["describe", Enum.uniq(ids)],
        opts
      )
    end
  end

  @doc "Resolves an authorized ID using the host's current binding; never serialize the module."
  @spec resolve(term(), term()) :: {:ok, module(), map()} | {:error, String.t()}
  def resolve(id, scope) do
    with {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, record} <- find(snapshot, id) do
      {:ok, record.entry.module, record.entry.base}
    end
  end

  @doc "Fingerprints one binding and its public contract, independent of unrelated grants."
  @spec fingerprint(term(), term()) :: {:ok, String.t()} | {:error, String.t()}
  def fingerprint(id, scope) do
    with {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, record} <- find(snapshot, id) do
      {:ok,
       Snapshot.digest([
         Atom.to_string(record.entry.module),
         record.entry.base,
         record.definition
       ])}
    end
  end

  @doc "Returns authorized function IDs for sandbox descriptors; invalid catalogues grant nothing."
  @spec function_ids(term()) :: [String.t()]
  def function_ids(scope) do
    case Snapshot.build(scope) do
      {:ok, snapshot} -> Enum.map(snapshot.records, & &1.definition["id"])
      {:error, _} -> []
    end
  end

  @doc "Runs up to eight non-nested string-keyed discovery requests under one total byte budget."
  @spec batch(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def batch(requests, scope, opts \\ []) do
    with :ok <- requests_valid(requests),
         {:ok, opts} <- Page.options(opts, [:max_bytes]),
         {:ok, snapshot} <- Snapshot.build(scope) do
      batch_results(requests, snapshot, opts.max_bytes)
    end
  end

  defp search_snapshot(query, snapshot, opts) do
    records = in_namespace(snapshot.records, opts.namespace)
    by_id = Map.new(records, &{&1.definition["id"], &1.definition})

    cards =
      records
      |> Enum.map(& &1.definition)
      |> Ranker.rank(query)
      |> Enum.map(fn {id, _score} -> Map.take(by_id[id], @card_fields) end)

    Page.render(
      cards,
      "results",
      snapshot.revision,
      ["search", query.normalized, query.terms, opts.namespace],
      opts
    )
  end

  defp in_namespace(records, nil), do: records

  defp in_namespace(records, namespace),
    do: Enum.filter(records, &String.starts_with?(&1.definition["id"], namespace <> "."))

  defp namespace_valid(name) do
    if Page.valid_namespace?(name), do: :ok, else: {:error, "invalid namespace"}
  end

  defp ids_valid(ids) when is_list(ids) and length(ids) in 1..20 do
    if Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..128 and String.valid?(&1))),
      do: :ok,
      else: {:error, "function unavailable"}
  end

  defp ids_valid(_), do: {:error, "ids must contain 1..20 function IDs"}

  defp find(snapshot, id) do
    case Map.get(snapshot.by_id, id) do
      nil -> {:error, "function unavailable"}
      record -> {:ok, record}
    end
  end

  defp requested_definitions(ids, snapshot) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case find(snapshot, id) do
        {:ok, record} -> {:cont, {:ok, [record.definition | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, definitions} -> {:ok, Enum.reverse(definitions)}
      error -> error
    end
  end

  defp requests_valid(requests) when is_list(requests) and length(requests) in 1..8 do
    Enum.reduce_while(requests, :ok, fn request, :ok ->
      case validate_request(request) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp requests_valid(_), do: {:error, "batch must contain 1..8 requests"}

  defp validate_request(%{"op" => op} = request) do
    fields =
      case op do
        "search" -> ~w(op query limit namespace cursor)
        "describe" -> ~w(op ids limit cursor)
        "overview" -> ~w(op limit cursor)
        "namespace" -> ~w(op name limit cursor)
        _ -> []
      end

    if fields != [] and Map.keys(request) -- fields == [],
      do: :ok,
      else: {:error, "invalid batch operation or fields"}
  end

  defp validate_request(_), do: {:error, "invalid batch request"}

  defp batch_results(requests, snapshot, budget) do
    requests
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {request, index}, {:ok, acc} ->
      case run_request(request, snapshot, budget) do
        {:ok, result} ->
          results = Enum.reverse([%{"index" => index, "result" => result} | acc])
          response = batch_response(results, snapshot.revision, length(requests))

          if byte_size(JSON.encode!(response)) <= budget,
            do: {:cont, {:ok, [%{"index" => index, "result" => result} | acc]}},
            else: {:halt, {:ok, acc}}

        {:error, "response budget too small for a complete item"} when acc != [] ->
          {:halt, {:ok, acc}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, []} ->
        {:error, "response budget too small for a complete batch item"}

      {:ok, results} ->
        {:ok, batch_response(Enum.reverse(results), snapshot.revision, length(requests))}

      error ->
        error
    end
  end

  defp batch_response(results, revision, count) do
    %{
      "revision" => revision,
      "results" => results,
      "truncated" => length(results) < count,
      "next_index" => if(length(results) < count, do: length(results), else: nil)
    }
  end

  defp run_request(request, snapshot, budget) do
    opts =
      for {wire, key} <- [{"limit", :limit}, {"cursor", :cursor}, {"namespace", :namespace}],
          Map.has_key?(request, wire),
          do: {key, request[wire]}

    default = if request["op"] == "describe", do: 20, else: 5

    with {:ok, opts} <-
           Page.options([{:max_bytes, budget} | opts], [:namespace | @page_opts], default) do
      run_operation(request, snapshot, opts)
    end
  end

  defp run_operation(%{"op" => "search", "query" => query}, snapshot, opts) do
    with {:ok, query} <- Ranker.query(query), do: search_snapshot(query, snapshot, opts)
  end

  defp run_operation(%{"op" => "describe", "ids" => ids}, snapshot, opts) do
    with :ok <- ids_valid(ids),
         {:ok, definitions} <- requested_definitions(Enum.uniq(ids), snapshot) do
      Page.render(
        definitions,
        "definitions",
        snapshot.revision,
        ["describe", Enum.uniq(ids)],
        opts
      )
    end
  end

  defp run_operation(%{"op" => "overview"}, snapshot, opts) do
    cards = Enum.map(snapshot.records, &Map.take(&1.definition, @card_fields))
    Page.render(cards, "results", snapshot.revision, ["overview"], opts)
  end

  defp run_operation(%{"op" => "namespace", "name" => name}, snapshot, opts) do
    with :ok <- namespace_valid(name) do
      cards =
        snapshot.records |> in_namespace(name) |> Enum.map(&Map.take(&1.definition, @card_fields))

      Page.render(cards, "results", snapshot.revision, ["namespace", name], opts)
    end
  end

  defp run_operation(_, _, _), do: {:error, "missing batch operation fields"}
end
