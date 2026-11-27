defmodule H.Provider.ReqLLM.OpenRouter do
  @moduledoc false

  alias ReqLLM.Providers.OpenRouter
  alias ReqLLM.Streaming.Decoder

  # ReqLLM 1.30's default decoder drops the returned model, and its usage
  # normalizer discards OpenRouter's reported cost in favor of catalog pricing.
  # Keep the stock OpenRouter request and codec, but retain only these two facts.
  def stream(model, context, opts) do
    with {:ok, opts} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             OpenRouter,
             :chat,
             model,
             opts
           ) do
      opts =
        Keyword.update(
          opts,
          :provider_options,
          [openrouter_usage: %{include: true}],
          fn options ->
            Keyword.update(options, :openrouter_usage, %{include: true}, fn
              usage when is_map(usage) -> Map.put(usage, :include, true) |> Map.delete("include")
              _ -> %{include: true}
            end)
          end
        )

      ReqLLM.Streaming.start_stream(__MODULE__, model, context, opts)
    end
  end

  def stream_transport(_model, _opts), do: :in_process

  def attach_in_process_stream(model, context, opts) do
    with {:ok, request} <- OpenRouter.attach_stream(model, context, opts, nil) do
      timeout = Keyword.fetch!(opts, :receive_timeout)
      finch = ReqLLM.Application.finch_name()

      {:ok,
       Stream.resource(
         fn ->
           key =
             Enum.find_value(request.headers, fn
               {name, "Bearer " <> key} ->
                 if String.downcase(name) == "authorization", do: key

               _ ->
                 nil
             end)

           Process.put({__MODULE__, :api_key}, key)
           ref = Finch.async_request(request, finch, receive_timeout: timeout)
           {ref, Decoder.new(provider_mod: __MODULE__, model: model)}
         end,
         &receive_chunks(&1, timeout),
         fn {ref, _} ->
           Process.delete({__MODULE__, :api_key})
           Finch.cancel_async_request(ref)
         end
       )}
    else
      {:error, _} -> {:error, :openrouter_invalid_request}
    end
  rescue
    _ -> {:error, :openrouter_invalid_request}
  end

  def decode_stream_event(%{data: %{"error" => _}}, _model) do
    [
      ReqLLM.StreamChunk.meta(%{
        finish_reason: :error,
        error: :openrouter_stream_failed,
        terminal?: true
      })
    ]
  end

  def decode_stream_event(%{data: data} = event, model) when is_map(data) do
    facts = %{}

    facts =
      case data["model"] do
        id when is_binary(id) and byte_size(id) <= 256 ->
          if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9][A-Za-z0-9._:\/-]*\z/, id) and
               H.Credentials.sanitize(id) == id and not contains_key?(id),
             do: Map.put(facts, :openrouter_returned_model, id),
             else: facts

        _ ->
          facts
      end

    facts =
      case data["usage"] do
        %{"cost" => cost} when is_number(cost) and cost >= 0 and cost <= 1_000_000 ->
          Map.put(facts, :openrouter_reported_cost, cost * 1.0)

        _ ->
          facts
      end

    prefix = if map_size(facts) == 0, do: [], else: [ReqLLM.StreamChunk.meta(facts)]
    # Do not retain arbitrary provider fields via response_id or usage extras.
    usage =
      case data["usage"] do
        usage when is_map(usage) ->
          usage
          |> safe_details(["prompt_tokens", "completion_tokens", "total_tokens"])
          |> Map.put(
            "prompt_tokens_details",
            safe_details(usage["prompt_tokens_details"], ["cached_tokens", "cache_write_tokens"])
          )
          |> Map.put(
            "completion_tokens_details",
            safe_details(usage["completion_tokens_details"], ["reasoning_tokens"])
          )

        _ ->
          nil
      end

    safe_data = data |> Map.delete("id") |> Map.put("usage", usage)
    prefix ++ OpenRouter.decode_stream_event(%{event | data: safe_data}, model)
  end

  def decode_stream_event(event, model), do: OpenRouter.decode_stream_event(event, model)

  defp safe_details(details, keys) when is_map(details) do
    details
    |> Map.take(keys)
    |> Enum.filter(fn {_key, value} -> is_integer(value) and value >= 0 end)
    |> Map.new()
  end

  defp safe_details(_, _), do: %{}

  defp contains_key?(id) do
    case Process.get({__MODULE__, :api_key}) do
      key when is_binary(key) and key != "" -> String.contains?(id, key)
      _ -> false
    end
  end

  # No ReqLLM FinchClient: it logs non-2xx bodies, which can echo credentials.
  # This transport does not retry or follow redirects and emits no response body.
  defp receive_chunks({ref, decoder} = state, timeout) do
    receive do
      {^ref, {:status, status}} when status in 200..299 ->
        {[], state}

      {^ref, {:status, status}} ->
        {[{:error, {:openrouter_http_status, status}}], state}

      {^ref, {:headers, _}} ->
        {[], state}

      {^ref, {:data, bytes}} ->
        case Decoder.decode(bytes, decoder) do
          {:ok, chunks, _, decoder} -> {chunks, {ref, decoder}}
          {:error, _, _} -> {[{:error, :openrouter_stream_failed}], state}
        end

      {^ref, :done} ->
        {chunks, terminal?, decoder} = Decoder.flush_protocol(decoder)
        tail = if terminal?, do: [], else: [{:error, :openrouter_stream_interrupted}]
        {chunks ++ tail, {ref, decoder}}

      {^ref, {:error, _}} ->
        {[{:error, :openrouter_transport_failed}], state}
    after
      timeout -> {[{:error, :timeout}], state}
    end
  rescue
    _ -> {[{:error, :openrouter_stream_failed}], state}
  end
end
