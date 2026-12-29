defmodule H.CodeMode.Catalogue do
  @moduledoc """
  Capability-filtered Code Mode contracts, with bounded discovery and stable fingerprints.

  A list of tool names retains the seven built-in bindings. A host-derived scope
  `%{capabilities: names, tools: %{name => module}}` instead uses the current tool
  map authoritatively. Registered trusted `H.Tool` extensions opt in with an exact
  `code_mode/0` metadata map (`:id`, `:summary`, `:aliases`, `:tags`, `:version`).
  Neither submitted arguments nor a process registry can grant authority.

  Discovery calls metadata callbacks, never `execute/2`. Raw metadata is capped
  at 8 MiB across at most 10,000 registered tools, with 49,152 bytes per record.
  Snapshots retain raw contracts and lexical indexes; declarations and examples
  are enriched only for requested definitions/top hits. Metadata callbacks are
  trusted, pure installation code, not sandboxed or forcibly time-bounded. Malformed or colliding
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
  @execution_fields ~w(id version input_schema mutating replay_policy)

  @doc """
  Validates one ephemeral immutable catalogue for reuse within a preparation/request.

  Pass the returned value as scope to catalogue operations to avoid repeated
  metadata callbacks. Never persist it (it contains runtime module bindings), and
  rebuild from current host scope at each dispatch authorization boundary.
  """
  @spec snapshot(term()) :: {:ok, struct()} | {:error, String.t()}
  def snapshot(scope), do: Snapshot.build(scope)

  @doc """
  Searches the authorized corpus with limit, namespace, cursor, max_bytes and include.

  `include` (0..2, default 0) adds compact contract text to that many top-ranked
  matches, not every page. Signature/declaration/result semantics are capped at
  512/2048/512 UTF-8 bytes and 64/256/64 whitespace-delimited words respectively.
  `compact_truncated` explicitly marks shortened text. These are display hints,
  not complete schemas; use describe for authoritative definitions.
  """
  @spec search(term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def search(query, scope, opts \\ []) do
    with {:ok, query} <- Ranker.query(query),
         {:ok, opts} <- Page.options(opts, [:namespace, :include | @page_opts]),
         {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, page} <- prepare_search(query, snapshot, opts) do
      Page.render_prepared(page, opts.max_bytes)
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

  @doc "Lists sorted namespace/count summaries of authorized functions only, with bounded pagination."
  @spec namespaces(term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def namespaces(scope, opts \\ []) do
    with {:ok, opts} <- Page.options(opts, @page_opts),
         {:ok, snapshot} <- Snapshot.build(scope) do
      Page.render(
        namespace_summaries(snapshot),
        "results",
        snapshot.revision,
        ["namespaces"],
        opts
      )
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

  @doc """
  Fingerprints module identity, fixed arguments and execution-relevant contract fields.

  Includes id, version, input_schema, mutating and replay_policy, not enrichment
  prose or unrelated grants. Re-resolve current host authority before dispatch;
  a fingerprint is not an authorization token.
  """
  @spec fingerprint(term(), term()) :: {:ok, String.t()} | {:error, String.t()}
  def fingerprint(id, scope) do
    with {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, record} <- find(snapshot, id) do
      {:ok,
       Snapshot.digest([
         Atom.to_string(record.entry.module),
         record.entry.base,
         execution_contract(record.definition)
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
         {:ok, snapshot} <- Snapshot.build(scope),
         {:ok, pages} <- prepare_requests(requests, snapshot) do
      batch_results(pages, snapshot, opts.max_bytes)
    end
  end

  defp prepare_search(query, snapshot, opts) do
    records = in_namespace(snapshot.records, opts.namespace)
    by_id = Map.new(records, &{&1.definition["id"], &1.definition})

    cards =
      records
      |> Enum.map(&record_index/1)
      |> Ranker.rank_indexed(query)
      |> Enum.with_index()
      |> Enum.map(fn {{id, _score}, index} -> search_card(by_id[id], index < opts.include) end)

    Page.prepare(
      cards,
      "results",
      snapshot.revision,
      ["search", query.normalized, query.terms, opts.namespace, opts.include],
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
        {:ok, record} -> {:cont, {:ok, [enrich(record.definition) | acc]}}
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
        "search" -> ~w(op query limit namespace cursor include)
        "describe" -> ~w(op ids limit cursor)
        "overview" -> ~w(op limit cursor)
        "namespaces" -> ~w(op limit cursor)
        "namespace" -> ~w(op name limit cursor)
        _ -> []
      end

    if fields != [] and Map.keys(request) -- fields == [],
      do: :ok,
      else: {:error, "invalid batch operation or fields"}
  end

  defp validate_request(_), do: {:error, "invalid batch request"}

  defp prepare_requests(requests, snapshot) do
    Enum.reduce_while(requests, {:ok, []}, fn request, {:ok, acc} ->
      with {:ok, opts} <- request_options(request),
           {:ok, page} <- prepare_operation(request, snapshot, opts) do
        {:cont, {:ok, [page | acc]}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, pages} -> {:ok, Enum.reverse(pages)}
      error -> error
    end
  end

  defp batch_results(pages, snapshot, budget) do
    pages
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {page, index}, {:ok, acc} ->
      # Reserve the exact enclosing JSON size before fitting this operation.
      # Use the larger continuation shape so earlier results remain within cap
      # if the following operation cannot fit.
      placeholder = Enum.reverse([%{"index" => index, "result" => nil} | acc])
      wrapper = batch_response(placeholder, snapshot.revision, length(pages))

      reserve =
        max(
          encoded_size(wrapper),
          encoded_size(%{wrapper | "truncated" => true, "next_index" => 8})
        ) - 4

      case Page.render_prepared(page, budget - reserve) do
        {:ok, result} -> {:cont, {:ok, [%{"index" => index, "result" => result} | acc]}}
        {:error, "response budget too small for a complete item"} -> {:halt, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, []} ->
        {:error, "response budget too small for a complete batch item"}

      {:ok, results} ->
        {:ok, batch_response(Enum.reverse(results), snapshot.revision, length(pages))}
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

  defp encoded_size(data), do: byte_size(JSON.encode!(data))

  defp request_options(request) do
    opts =
      for {wire, key} <- [
            {"limit", :limit},
            {"cursor", :cursor},
            {"namespace", :namespace},
            {"include", :include}
          ],
          Map.has_key?(request, wire),
          do: {key, request[wire]}

    default = if request["op"] == "describe", do: 20, else: 5

    allowed =
      if request["op"] == "search", do: [:namespace, :include | @page_opts], else: @page_opts

    Page.options(opts, allowed, default)
  end

  defp prepare_operation(%{"op" => "search", "query" => query}, snapshot, opts) do
    with {:ok, query} <- Ranker.query(query), do: prepare_search(query, snapshot, opts)
  end

  defp prepare_operation(%{"op" => "describe", "ids" => ids}, snapshot, opts) do
    with :ok <- ids_valid(ids),
         {:ok, definitions} <- requested_definitions(Enum.uniq(ids), snapshot) do
      Page.prepare(
        definitions,
        "definitions",
        snapshot.revision,
        ["describe", Enum.uniq(ids)],
        opts
      )
    end
  end

  defp prepare_operation(%{"op" => "overview"}, snapshot, opts) do
    cards = Enum.map(snapshot.records, &Map.take(&1.definition, @card_fields))
    Page.prepare(cards, "results", snapshot.revision, ["overview"], opts)
  end

  defp prepare_operation(%{"op" => "namespaces"}, snapshot, opts) do
    Page.prepare(
      namespace_summaries(snapshot),
      "results",
      snapshot.revision,
      ["namespaces"],
      opts
    )
  end

  defp prepare_operation(%{"op" => "namespace", "name" => name}, snapshot, opts) do
    with :ok <- namespace_valid(name) do
      cards =
        snapshot.records |> in_namespace(name) |> Enum.map(&Map.take(&1.definition, @card_fields))

      Page.prepare(cards, "results", snapshot.revision, ["namespace", name], opts)
    end
  end

  defp prepare_operation(_, _, _), do: {:error, "missing batch operation fields"}

  defp namespace_summaries(snapshot) do
    snapshot.records
    |> Enum.frequencies_by(fn record ->
      hd(String.split(record.definition["id"], ".", parts: 2))
    end)
    |> Enum.sort()
    |> Enum.map(fn {namespace, count} -> %{"namespace" => namespace, "count" => count} end)
  end

  defp search_card(definition, false), do: Map.take(definition, @card_fields)

  defp search_card(definition, true) do
    definition = enrich(definition)
    {signature, signature_cut?} = Page.compact_text(definition["signature"], 512, 64)

    {declaration, declaration_cut?} =
      Page.compact_text(Map.get(definition, "declaration", signature), 2048, 256)

    semantics = get_in(definition, ["result_contract", "semantics"])
    {semantics, semantics_cut?} = Page.compact_text(semantics, 512, 64)

    definition
    |> Map.take(@card_fields)
    |> Map.merge(%{
      "signature" => signature,
      "declaration" => declaration,
      "result_semantics" => semantics,
      "compact_truncated" => signature_cut? or declaration_cut? or semantics_cut?
    })
  end

  defp record_index(%{index: index}), do: index
  defp record_index(record), do: Ranker.index(record.definition)

  defp enrich(definition), do: H.CodeMode.Contracts.enrich(definition)

  defp execution_contract(definition) do
    definition
    |> Map.take(@execution_fields)
    |> Map.update!("input_schema", &execution_schema/1)
  end

  # Only schema positions are visited. A property literally called description,
  # or a default/const/enum object containing that key, remains significant.
  defp execution_schema(schema) when is_map(schema) do
    schema
    |> Map.drop(~w(description title examples $comment))
    |> Map.new(fn
      {key, schemas}
      when key in ~w(properties patternProperties $defs definitions dependentSchemas dependencies) and
             is_map(schemas) ->
        {key, Map.new(schemas, fn {name, child} -> {name, execution_schema(child)} end)}

      {key, schemas} when key in ~w(allOf anyOf oneOf prefixItems items) and is_list(schemas) ->
        {key, Enum.map(schemas, &execution_schema/1)}

      {key, child}
      when key in ~w(items additionalItems additionalProperties unevaluatedProperties unevaluatedItems contains propertyNames not if then else contentSchema) ->
        {key, execution_schema(child)}

      pair ->
        pair
    end)
  end

  defp execution_schema(value), do: value
end
