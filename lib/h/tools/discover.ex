defmodule H.Tools.Discover do
  @moduledoc """
  Pure, bounded discovery adapter for the authorized Code Mode catalogue.

  Only atom-keyed `context.code_mode_capabilities` and `context.code_mode_tools`
  select the host-owned scope. Submitted arguments, metadata, model-facing tool
  selections and string-keyed context data cannot grant authority. Discovery
  needs no WASM runner and performs no tool execution. Inside Code Mode,
  `await api(query)` uses this same argument schema, including `op`. Legacy manual
  contexts without `:code_mode_tools` retain fixed built-in list-scope compatibility;
  an explicit empty or invalid runtime map never falls back to those bindings.
  """

  @behaviour H.Tool

  alias H.CodeMode.Catalogue

  @operations ~w(overview namespaces namespace search describe)
  @fields %{
    "overview" => ~w(op cursor limit),
    "namespaces" => ~w(op cursor limit),
    "namespace" => ~w(op namespace cursor limit),
    "search" => ~w(op query namespace cursor limit include),
    "describe" => ~w(op ids cursor limit),
    "batch" => ~w(op requests)
  }
  @max_batch 8
  @max_cursor 512

  @impl true
  def name, do: "discover"

  @impl true
  def description do
    "Browse authorized Code Mode namespaces and cards, search, describe exact contracts, or batch discovery requests. No tool effects or WASM required. Inside code, await api(query) uses these same arguments, including op."
  end

  @impl true
  def parameters_schema do
    single = operation_schema(@operations)
    batch = %{"type" => "array", "minItems" => 1, "maxItems" => @max_batch, "items" => single}
    operation_schema(@operations ++ ["batch"], batch)
  end

  @impl true
  def replay, do: :safe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(args, %{code_mode_capabilities: names} = context) when is_list(names) do
    if valid_names?(names) do
      scope =
        case Map.fetch(context, :code_mode_tools) do
          {:ok, tools} -> %{capabilities: names, tools: tools}
          :error -> names
        end

      with {:ok, request} <- validate_request(args, true),
           {:ok, result} <- dispatch(request, scope) do
        {:ok, output(JSON.encode!(result), result, nil)}
      else
        {:error, message} -> {:error, output(message, %{}, "invalid_request")}
      end
    else
      unavailable()
    end
  end

  @impl true
  def execute(_, _), do: unavailable()

  defp operation_schema(operations, batch \\ nil) do
    properties = %{
      "op" => %{"type" => "string", "enum" => operations},
      "query" => text_schema(1024),
      "namespace" => Map.put(text_schema(64), "pattern", "^[a-z][a-z0-9_]*$"),
      "cursor" => text_schema(@max_cursor),
      "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => 20},
      "include" => %{
        "type" => "integer",
        "minimum" => 0,
        "maximum" => 2,
        "default" => 0,
        "description" => "Include compact contracts for this many top search hits (0..2)."
      },
      "ids" => %{
        "type" => "array",
        "minItems" => 1,
        "maxItems" => 20,
        "items" => text_schema(128)
      }
    }

    properties = if batch, do: Map.put(properties, "requests", batch), else: properties

    %{
      "type" => "object",
      "properties" => properties,
      "required" => ["op"],
      "additionalProperties" => false,
      "oneOf" => Enum.map(operations, &operation_branch(&1, properties))
    }
  end

  defp operation_branch(op, properties) do
    required =
      case op do
        op when op in ["overview", "namespaces"] -> ["op"]
        "namespace" -> ["op", "namespace"]
        "search" -> ["op", "query"]
        "describe" -> ["op", "ids"]
        "batch" -> ["op", "requests"]
      end

    %{
      "properties" => properties |> Map.take(@fields[op]) |> Map.put("op", %{"const" => op}),
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp text_schema(max), do: %{"type" => "string", "minLength" => 1, "maxLength" => max}

  defp valid_names?([]), do: true
  defp valid_names?([name | rest]) when is_binary(name), do: valid_names?(rest)
  defp valid_names?(_), do: false

  defp validate_request(%{"op" => op} = args, allow_batch?)
       when op in @operations or op == "batch" do
    if (op != "batch" or allow_batch?) and Enum.all?(Map.keys(args), &(&1 in @fields[op])) do
      H.Schema.validate_map(args, field_specs(op))
    else
      {:error, "unexpected discovery fields or nested batch"}
    end
  end

  defp validate_request(_, _), do: {:error, "expected a discovery operation"}

  defp field_specs(op) do
    specs = [op: {:literal, op}]
    page = [cursor: {:custom, &text(&1, @max_cursor)}, limit: {:int, min: 1, max: 20}]

    case op do
      op when op in ["overview", "namespaces"] ->
        specs ++ page

      "namespace" ->
        specs ++ [{:namespace, {:custom, &text(&1, 64)}, required: true}] ++ page

      "search" ->
        specs ++
          [
            {:query, {:custom, &text(&1, 1024)}, required: true},
            {:namespace, {:custom, &text(&1, 64)}},
            {:include, {:int, min: 0, max: 2}}
          ] ++ page

      "describe" ->
        specs ++ [{:ids, {:custom, &ids/1}, required: true}] ++ page

      "batch" ->
        specs ++ [{:requests, {:custom, &requests/1}, required: true}]
    end
  end

  defp text(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    if String.valid?(value), do: {:ok, value}, else: {:error, "expected valid UTF-8"}
  end

  defp text(_, _), do: {:error, "string exceeds discovery bounds"}

  defp ids(values) when is_list(values) and length(values) in 1..20 do
    if Enum.all?(values, &match?({:ok, _}, text(&1, 128))),
      do: {:ok, values},
      else: {:error, "invalid function IDs"}
  end

  defp ids(_), do: {:error, "ids must contain 1..20 function IDs"}

  defp requests(values) when is_list(values) and length(values) in 1..@max_batch do
    Enum.reduce_while(values, {:ok, values}, fn request, acc ->
      case validate_request(request, false) do
        {:ok, _} -> {:cont, acc}
        error -> {:halt, error}
      end
    end)
  end

  defp requests(_), do: {:error, "requests must contain 1..8 discovery operations"}

  defp dispatch(%{op: "describe", ids: ids} = request, scope) do
    opts = request |> Map.take([:cursor, :limit]) |> Map.to_list()
    Catalogue.describe(ids, scope, opts)
  end

  defp dispatch(%{op: "batch", requests: requests}, scope) do
    # Catalogue's batch wire contract names the exact namespace with "name";
    # the model-facing tool consistently uses "namespace" for both operations.
    requests =
      Enum.map(requests, fn
        %{"op" => "namespace", "namespace" => name} = request ->
          request |> Map.delete("namespace") |> Map.put("name", name)

        request ->
          request
      end)

    Catalogue.batch(requests, scope)
  end

  defp dispatch(request, scope) do
    opts = request |> Map.take([:namespace, :cursor, :limit, :include]) |> Map.to_list()

    case request.op do
      "overview" ->
        Catalogue.overview(scope, opts)

      "namespaces" ->
        Catalogue.namespaces(scope, opts)

      "namespace" ->
        Catalogue.namespace(request.namespace, scope, Keyword.delete(opts, :namespace))

      "search" ->
        Catalogue.search(request.query, scope, opts)
    end
  end

  defp unavailable do
    {:error, output("Code Mode discovery is unavailable in this context.", %{}, "unavailable")}
  end

  defp output(text, details, diagnostic) do
    %{
      content: [%{"type" => "text", "text" => text}],
      details: details,
      is_error: not is_nil(diagnostic),
      diagnostic: diagnostic
    }
  end
end
