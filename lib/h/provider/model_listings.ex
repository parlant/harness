defmodule H.Provider.ModelListings do
  @moduledoc """
  Fetches bounded model listings from fixed, provider-owned endpoints. Rows
  contain provider-native IDs and optional catalog facts, never routing or auth
  data. Prices (when reported) are USD per million tokens.
  """

  alias H.{Accounts, Credentials}
  alias H.Accounts.Vault
  alias H.Provider.ReqLLM.Catalog
  alias H.Provider.Settings

  @providers [:openai, :anthropic, :google, :openrouter, :openai_codex]
  @urls %{
    openai: "https://api.openai.com/v1/models",
    anthropic: "https://api.anthropic.com/v1/models",
    google: "https://generativelanguage.googleapis.com/v1beta/models",
    openrouter: "https://openrouter.ai/api/v1/models",
    openai_codex:
      "https://raw.githubusercontent.com/openai/codex/main/codex-rs/models-manager/models.json"
  }
  @max_pages 6
  @max_bytes 4 * 1024 * 1024
  @max_tokens 10_000_000
  @max_string_bytes 160

  @openai_ids ~r/\A(?:gpt-4(?:-turbo|o(?:-mini)?|\.1(?:-mini|-nano)?)|o(?:1|3(?:-mini)?|4-mini)|gpt-5(?:\.\d{1,2})?(?:-mini|-nano|-pro|-codex(?:-mini|-max)?)?|gpt-[56](?:\.\d{1,2})?-(?:astra|sol|luna|terra)(?:-pro)?)(?:-\d{4}-\d{2}-\d{2})?\z/
  @codex_id ~r/\Agpt-[56](?:\.\d{1,2})?(?:-(?:astra|sol|luna|terra|codex(?:-mini|-max|-spark)?))?\z/
  @claude_ids ~r/\Aclaude-(?:(?:haiku|sonnet|opus|fable|mythos)-[3-9](?:-\d{1,2})?|3(?:-[57])?-(?:haiku|sonnet|opus))(?:-\d{8}|-latest)?\z/
  @gemini_ids ~r/\Agemini-(?:2\.5|[34](?:\.\d{1,2})?)-(?:pro|flash(?:-lite)?|neon|hydrogen|carbon|argon)(?:-preview)?(?:-\d{2}-\d{2}|-\d{3})?\z/
  @router_ids ~r/\A[a-z0-9][a-z0-9._-]*\/[a-z0-9][a-z0-9._-]*(?::free)?\z/

  @doc "Returns the stock provider atoms supported for live model-listing fetches."
  @spec providers() :: [atom()]
  def providers, do: @providers

  @doc "Fetches and normalizes bounded model listing pages for `provider`."
  @spec fetch(atom(), map()) :: {:ok, [map()]} | {:error, atom()}
  def fetch(provider, config) when provider in @providers and is_map(config) do
    if config[:skip_credentials] == true or is_function(config[:stream_fn]) do
      {:error, :not_configured}
    else
      with {:ok, key} <- listing_key(provider, config) do
        req = request(provider, key, config[:model_listings_plug])
        client = %{request: req, provider: provider, key: key}
        init_state = %{cursor: nil, seen: MapSet.new(), by_id: %{}, order: [], bytes: @max_bytes}
        fetch_pages(client, init_state)
      end
    end
  end

  def fetch(_provider, _config), do: {:error, :unsupported_provider}

  @doc false
  @spec request(atom(), String.t() | nil, term()) :: Req.Request.t()
  def request(provider, key, plug \\ nil) do
    options = [
      url: Map.fetch!(@urls, provider),
      redirect: false,
      retry: false,
      raw: true,
      connect_options: [
        timeout: 3_000,
        protocols: [:http1],
        transport_opts: [partial_chain: fn _ -> :unknown_ca end]
      ],
      receive_timeout: 4_000,
      request_timeout: 8_000
    ]

    auth =
      case provider do
        :openai -> [{"authorization", "Bearer " <> key}]
        :anthropic -> [{"x-api-key", key}, {"anthropic-version", "2023-06-01"}]
        :google -> [{"x-goog-api-key", key}]
        _ -> []
      end

    # Do not inherit Req defaults (plugins, proxy, auth, params, etc.) from
    # unrelated consumers. Only the local, in-memory test hook replaces I/O.
    Req.Request.new()
    |> Req.Steps.attach()
    |> Req.merge(
      Keyword.merge(options,
        headers: [{"accept", "application/json"}, {"accept-encoding", "identity"} | auth],
        plug: plug
      )
    )
  end

  defp listing_key(provider, %{public_model_listings: true})
       when provider in [:openrouter, :openai_codex],
       do: {:ok, nil}

  defp listing_key(:openai_codex, config) do
    status =
      if config[:accounts] do
        Accounts.codex_status(config.accounts, get_in(config, [:codex_account_policy, :sources]))
      end

    opts = Keyword.put(config[:credentials_opts] || [], :settings, Settings.read(config))

    cond do
      status == :signed_in -> {:ok, nil}
      Credentials.configured?(:openai_codex, opts) -> {:ok, nil}
      match?({:error, _}, status) -> {:error, :credentials_unavailable}
      true -> {:error, :not_configured}
    end
  end

  defp listing_key(:openrouter, config) do
    with {:ok, _key} <- resolve_key(:openrouter, config), do: {:ok, nil}
  end

  defp listing_key(provider, config), do: resolve_key(provider, config)

  # Inference options can point to private gateways even for stock providers.
  # Only the stock provider's vault alias or dedicated environment key can
  # authorize a request to its listing endpoint.
  defp resolve_key(provider, config) do
    opts = Keyword.take(config[:credentials_opts] || [], [:env])

    case resolve_raw_key(provider, config[:accounts], opts) do
      {:ok, %{api_key: key}} ->
        if Vault.api_key?(key), do: {:ok, key}, else: {:error, :credentials_unavailable}

      {:error, {:missing_env, _}} ->
        {:error, :not_configured}

      {:error, {:empty_api_key, _}} ->
        {:error, :not_configured}

      _ ->
        {:error, :credentials_unavailable}
    end
  end

  defp resolve_raw_key(provider, nil, opts), do: Credentials.resolve(provider, opts)

  defp resolve_raw_key(provider, accounts, opts) do
    case Accounts.resolve_api_key(accounts, provider) do
      :not_configured -> Credentials.resolve(provider, opts)
      result -> result
    end
  end

  defp fetch_pages(
         %{request: request, provider: provider, key: key} = client,
         %{cursor: cursor, seen: seen, by_id: by_id, order: order, bytes: bytes} = state
       ) do
    with {:ok, page, bytes} <- get_page(request, params(provider, cursor), bytes),
         {:ok, entries, next} <- page_entries(provider, page) do
      {by_id, order} =
        Enum.reduce(entries, {by_id, order}, fn entry, {by_id, order} ->
          case normalize(provider, entry, key) do
            %{"id" => id} = row when not is_map_key(by_id, id) ->
              {Map.put(by_id, id, row), [id | order]}

            _ ->
              {by_id, order}
          end
        end)

      cond do
        is_nil(next) ->
          {:ok, Enum.map(Enum.reverse(order), &Map.fetch!(by_id, &1))}

        MapSet.member?(seen, next) or (key && String.contains?(next, key)) ->
          {:error, :invalid_response}

        MapSet.size(seen) + 1 >= @max_pages ->
          {:error, :too_many_pages}

        true ->
          next_state = %{
            state
            | cursor: next,
              seen: MapSet.put(seen, next),
              by_id: by_id,
              order: order,
              bytes: bytes
          }

          fetch_pages(client, next_state)
      end
    end
  end

  defp params(:google, nil), do: [pageSize: 100]
  defp params(:google, cursor), do: [pageSize: 100, pageToken: cursor]
  defp params(:anthropic, nil), do: [limit: 100, "lifecycle[]": "active"]
  defp params(:anthropic, cursor), do: [limit: 100, "lifecycle[]": "active", after_id: cursor]
  defp params(_, _), do: []

  defp get_page(request, params, budget) do
    into = fn
      {:data, chunk}, {req, %Req.Response{status: 200, body: body} = resp} ->
        {size, chunks} = if body == "", do: {0, []}, else: body
        size = size + byte_size(chunk)

        cond do
          size > budget ->
            {:halt, {req, %{resp | body: :too_large}}}

          Req.Response.get_header(resp, "content-encoding") not in [[], ["identity"]] ->
            {:halt, {req, %{resp | body: :unsupported_encoding}}}

          true ->
            {:cont, {req, %{resp | body: {size, [chunk | chunks]}}}}
        end

      {:data, _}, pair ->
        {:halt, pair}
    end

    case Req.get(request, params: params, into: into) do
      {:ok, %Req.Response{status: 200, body: {size, chunks}}} ->
        case chunks |> Enum.reverse() |> IO.iodata_to_binary() |> Jason.decode(strings: :copy) do
          {:ok, %{} = page} -> {:ok, page, budget - size}
          _ -> {:error, :invalid_response}
        end

      {:ok, %Req.Response{status: 200, body: :too_large}} ->
        {:error, :response_too_large}

      {:ok, %Req.Response{status: 200}} ->
        {:error, :invalid_response}

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, :unauthorized}

      {:ok, %Req.Response{status: 429}} ->
        {:error, :rate_limited}

      {:ok, %Req.Response{}} ->
        {:error, :http_error}

      {:error, _} ->
        {:error, :transport_error}
    end
  rescue
    # Neither exception messages nor bodies are suitable for logging or returning.
    _ -> {:error, :transport_error}
  catch
    :exit, _ -> {:error, :transport_error}
  end

  defp page_entries(:anthropic, %{"data" => entries, "has_more" => false}) when is_list(entries),
    do: {:ok, entries, nil}

  defp page_entries(:anthropic, %{"data" => entries, "has_more" => true, "last_id" => cursor})
       when is_list(entries) and is_binary(cursor) and byte_size(cursor) in 1..@max_string_bytes do
    if Regex.match?(~r/\A[a-zA-Z0-9._-]+\z/, cursor),
      do: {:ok, entries, cursor},
      else: {:error, :invalid_response}
  end

  defp page_entries(:google, %{"models" => entries} = page) when is_list(entries) do
    case page["nextPageToken"] do
      token when token in [nil, ""] ->
        {:ok, entries, nil}

      token when is_binary(token) and byte_size(token) <= 1024 ->
        if Regex.match?(~r/\A[!-~]+\z/, token),
          do: {:ok, entries, token},
          else: {:error, :invalid_response}

      _ ->
        {:error, :invalid_response}
    end
  end

  defp page_entries(:openai_codex, %{"models" => entries}) when is_list(entries),
    do: {:ok, entries, nil}

  defp page_entries(provider, %{"data" => entries})
       when provider in [:openai, :openrouter] and is_list(entries),
       do: {:ok, entries, nil}

  defp page_entries(_, _), do: {:error, :invalid_response}

  # OpenAI lists availability, not capability or limits. Match only known
  # Responses/tool-chat families, rather than all IDs with a "gpt-" prefix.
  defp normalize(:openai, %{"id" => id} = entry, key) do
    if valid_id?(id, @openai_ids, key) and entry["object"] in [nil, "model"] and
         entry["owned_by"] in [nil, "openai", "system"] and is_nil(entry["shutdown_date"]) do
      %{"id" => id}
    end
  end

  defp normalize(:anthropic, %{"id" => id} = entry, key) do
    if valid_id?(id, @claude_ids, key) and entry["type"] in [nil, "model"] and
         entry["lifecycle"] in [nil, "active"] do
      caps = entry["capabilities"]

      thinking_types =
        for type <- ~w(adaptive enabled disabled between_tools),
            Catalog.get_nested(caps, ["thinking", "types", type, "supported"]) == true,
            do: type

      row(id, key, %{
        "name" => entry["display_name"],
        "thinking_types" => if(thinking_types != [], do: thinking_types),
        "context" => entry["max_input_tokens"],
        "output" => entry["max_tokens"],
        "reasoning" => supported(caps, "thinking"),
        "images" => supported(caps, "image_input")
      })
    end
  end

  defp normalize(
         :google,
         %{"name" => "models/" <> id, "supportedGenerationMethods" => methods} = m,
         key
       )
       when is_list(methods) do
    if "generateContent" in methods and valid_id?(id, @gemini_ids, key) do
      row(id, key, %{
        "name" => m["displayName"],
        "context" => m["inputTokenLimit"],
        "output" => m["outputTokenLimit"],
        "reasoning" => m["thinking"]
      })
    end
  end

  defp normalize(
         :openrouter,
         %{
           "id" => id,
           "architecture" => %{"input_modalities" => inputs, "output_modalities" => ["text"]},
           "supported_parameters" => supported
         } = entry,
         key
       )
       when is_list(inputs) and is_list(supported) do
    if valid_id?(id, @router_ids, key) and not String.starts_with?(id, "openrouter/") and
         "text" in inputs and "tools" in supported and
         Enum.all?(inputs ++ supported, &is_binary/1) do
      {top_context, output} =
        case entry["top_provider"] do
          %{} = top -> {top["context_length"], top["max_completion_tokens"]}
          _ -> {nil, nil}
        end

      context =
        [entry["context_length"], top_context]
        |> Enum.filter(&limit?/1)
        |> Enum.min(fn -> nil end)

      row(id, key, %{
        "name" => entry["name"],
        "context" => context,
        "output" => output,
        "images" => "image" in inputs,
        "reasoning" =>
          if(
            Enum.any?(["reasoning", "reasoning_effort", "include_reasoning"], &(&1 in supported)),
            do: true
          ),
        "tools" => true
      })
      |> Map.merge(router_prices(entry["pricing"]))
    end
  end

  defp normalize(
         :openai_codex,
         %{
           "slug" => id,
           "visibility" => "list",
           "supported_in_api" => true,
           "context_window" => context,
           "use_responses_lite" => lite
         } = entry,
         key
       )
       when is_boolean(lite) do
    if valid_id?(id, @codex_id, key) and limit?(context) and
         entry["allow_only_chatgpt_workspace_executor"] in [nil, false] and
         entry["allow_only_codex_cloud_agent_orchestrator"] in [nil, false] do
      images =
        case entry["input_modalities"] do
          inputs when is_list(inputs) ->
            if Enum.all?(inputs, &is_binary/1), do: "image" in inputs

          _ ->
            nil
        end

      row(id, key, %{
        "name" => entry["display_name"],
        "context" => context,
        "images" => images,
        "responses_lite" => lite
      })
    end
  end

  defp normalize(_, _, _), do: nil

  defp supported(caps, key) when is_map(caps) do
    case caps do
      %{^key => %{"supported" => value}} -> value
      _ -> nil
    end
  end

  defp supported(_, _), do: nil

  defp router_prices(%{} = prices) do
    # A scalar cannot represent a context-sensitive rate or a cache TTL tier.
    if prices["overrides"] in [nil, []] do
      for {field, source} <- [
            {"input_price", "prompt"},
            {"output_price", "completion"},
            {"cache_read_price", "input_cache_read"},
            {"cache_write_price", "input_cache_write"}
          ],
          not (field == "cache_write_price" and Map.has_key?(prices, "input_cache_write_1h")),
          price = price_per_million(prices[source]),
          is_number(price),
          into: %{},
          do: {field, price}
    else
      %{}
    end
  end

  defp router_prices(_), do: %{}

  defp price_per_million(value) when is_binary(value) and byte_size(value) in 1..32 do
    case Float.parse(value) do
      {value, ""} -> price_per_million(value)
      _ -> nil
    end
  end

  defp price_per_million(value) when is_number(value) and value >= 0 and value <= 1,
    do: value * 1_000_000

  defp price_per_million(_), do: nil

  defp row(id, key, fields) do
    Enum.reduce(fields, %{"id" => id}, fn
      {"name", name}, row when is_binary(name) and byte_size(name) in 1..@max_string_bytes ->
        if safe_string?(name, key) and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, name) do
          case String.trim(name) do
            "" -> row
            name -> Map.put(row, "name", name)
          end
        else
          row
        end

      {field, value}, row when field in ["context", "output"] ->
        if limit?(value), do: Map.put(row, field, value), else: row

      {"thinking_types", [_ | _] = types}, row ->
        Map.put(row, "thinking_types", types)

      {field, value}, row when is_boolean(value) ->
        Map.put(row, field, value)

      _, row ->
        row
    end)
  end

  defp limit?(limit), do: is_integer(limit) and limit in 1..@max_tokens

  defp valid_id?(id, pattern, key) do
    is_binary(id) and byte_size(id) in 1..@max_string_bytes and Regex.match?(pattern, id) and
      safe_string?(id, key)
  end

  defp safe_string?(value, key) do
    String.valid?(value) and Credentials.sanitize(value) == value and
      (is_nil(key) or not String.contains?(value, key))
  end
end
