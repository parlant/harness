defmodule H.Provider.ReqLLM.OpenRouter do
  @moduledoc false

  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.Providers.OpenRouter
  alias ReqLLM.Streaming.Decoder

  @reasoning_fields ~w(type id format index data text signature signature_encrypted summary)
  @reasoning_types ~w(reasoning.encrypted reasoning.text reasoning.summary)
  @max_reasoning_bytes 1_048_576
  @max_reasoning_details 256

  # Keep the stock OpenRouter request and codec, retaining the routed model,
  # reported cost, and validated reasoning details across stream chunks.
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
           Process.put({__MODULE__, :reasoning}, {[], 0, 0})
           ref = Finch.async_request(request, finch, receive_timeout: timeout)
           {ref, Decoder.new(provider_mod: __MODULE__, model: model), nil}
         end,
         &receive_chunks(&1, timeout),
         fn {ref, _, _} ->
           Process.delete({__MODULE__, :api_key})
           Process.delete({__MODULE__, :reasoning})
           Finch.cancel_async_request(ref)
         end
       )}
    else
      {:error, _} -> {:error, :openrouter_invalid_request}
    end
  rescue
    _ -> {:error, :openrouter_invalid_request}
  end

  # A usage-only frame and [DONE] are not evidence of a completed choice.
  # ReqLLM otherwise treats either as terminal and can finalize partial tool calls.
  def init_stream_state(_model), do: false

  def decode_stream_event(%{data: "[DONE]"} = event, model, finished?) do
    if finished? do
      {decode_stream_event(event, model), true}
    else
      {[ReqLLM.StreamChunk.meta(%{error: :openrouter_stream_interrupted, terminal?: true})],
       false}
    end
  end

  def decode_stream_event(%{data: data} = event, model, finished?) when is_map(data) do
    # Only choice zero can authorize and supply the resulting assistant turn.
    # Do not let a different choice overwrite its finish reason or tool calls.
    choices =
      case data["choices"] do
        choices when is_list(choices) -> Enum.filter(choices, &match?(%{"index" => 0}, &1))
        _ -> []
      end

    finished? =
      finished? or
        Enum.any?(choices, fn
          %{"finish_reason" => reason}
          when reason in [
                 "stop",
                 "tool_calls",
                 "length",
                 "max_tokens",
                 "max_output_tokens",
                 "content_filter"
               ] ->
            true

          _ ->
            false
        end)

    event = %{event | data: Map.put(data, "choices", choices)}
    chunks = decode_stream_event(event, model)

    chunks =
      if finished? or Map.has_key?(data, "error") or
           Enum.any?(chunks, &match?(%ReqLLM.StreamChunk{type: :meta, metadata: %{error: _}}, &1)) do
        chunks
      else
        Enum.map(chunks, fn
          %ReqLLM.StreamChunk{type: :meta, metadata: meta} = chunk ->
            %{chunk | metadata: Map.delete(meta, :terminal?)}

          chunk ->
            chunk
        end)
      end

    {chunks, finished?}
  end

  def decode_stream_event(event, model, finished?),
    do: {decode_stream_event(event, model), finished?}

  def decode_stream_event(%{data: %{"error" => error}}, _model) do
    status =
      case error do
        %{"code" => code} when is_integer(code) and code in 400..599 ->
          code

        %{"code" => <<a, b, c>>} when a in ?4..?5 and b in ?0..?9 and c in ?0..?9 ->
          (a - ?0) * 100 + (b - ?0) * 10 + c - ?0

        _ ->
          nil
      end

    reason =
      if status, do: {:openrouter_http_status, status, nil}, else: :openrouter_stream_failed

    [ReqLLM.StreamChunk.meta(%{finish_reason: :error, error: reason, terminal?: true})]
  end

  def decode_stream_event(%{data: data} = event, model) when is_map(data) do
    if safe_tool_controls?(data["choices"]) do
      decode_safe_stream_event(event, model)
    else
      # Do not pass unsafe identifiers to ReqLLM: it publishes them in stream
      # events and includes them in tool-argument warnings and telemetry. Fail
      # the whole turn rather than execute a partially decoded tool call.
      decode_stream_event(%{data: %{"error" => true}}, model)
    end
  end

  def decode_stream_event(event, model) do
    event |> OpenRouter.decode_stream_event(model) |> add_final_reasoning()
  end

  defp decode_safe_stream_event(%{data: data} = event, model) do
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

    # The metadata cache replaces earlier lists, so publish the complete list
    # only at termination. Never pass unvalidated details to the stock decoder.
    choices =
      case data["choices"] do
        choices when is_list(choices) -> Enum.map(choices, &take_reasoning/1)
        other -> other
      end

    safe_data = data |> Map.delete("id") |> Map.put("usage", usage) |> Map.put("choices", choices)
    chunks = prefix ++ OpenRouter.decode_stream_event(%{event | data: safe_data}, model)
    add_final_reasoning(chunks)
  end

  defp add_final_reasoning(chunks) do
    if Enum.any?(chunks, &Decoder.terminal_chunk?/1) do
      case Process.get({__MODULE__, :reasoning}) do
        {[_ | _] = items, _, _} ->
          [ReqLLM.StreamChunk.meta(%{reasoning_details: Enum.reverse(items)}) | chunks]

        _ ->
          chunks
      end
    else
      chunks
    end
  end

  defp take_reasoning(%{"delta" => delta} = choice) when is_map(delta) do
    case delta["reasoning_details"] do
      details when is_list(details) -> collect_reasoning(details)
      _ -> :ok
    end

    %{choice | "delta" => Map.delete(delta, "reasoning_details")}
  end

  defp take_reasoning(choice), do: choice

  defp collect_reasoning(details) do
    case Process.get({__MODULE__, :reasoning}) do
      {collected, count, bytes} ->
        result =
          Enum.reduce_while(details, {collected, count, bytes}, fn detail, {acc, count, size} ->
            cond do
              count >= @max_reasoning_details ->
                {:halt, {acc, count, size}}

              safe_reasoning?(detail) ->
                detail_size = byte_size(JSON.encode!(detail))

                if size + detail_size <= @max_reasoning_bytes do
                  normalized = %ReasoningDetails{
                    provider: :openrouter,
                    provider_data: detail,
                    index: nil
                  }

                  {:cont, {[normalized | acc], count + 1, size + detail_size}}
                else
                  {:cont, {acc, count, size}}
                end

              true ->
                {:cont, {acc, count, size}}
            end
          end)

        Process.put({__MODULE__, :reasoning}, result)

      _ ->
        :ok
    end
  end

  defp safe_reasoning?(detail) when is_map(detail) do
    detail["type"] in @reasoning_types and
      Enum.all?(detail, fn
        {"index", value} ->
          is_integer(value) and value >= 0 and value <= 1_000_000

        {"signature_encrypted", value} ->
          is_boolean(value)

        {key, value} when key in @reasoning_fields ->
          is_nil(value) or
            (is_binary(value) and byte_size(value) <= @max_reasoning_bytes and
               H.Credentials.sanitize(value) == value and not contains_key?(value))

        _ ->
          false
      end)
  end

  defp safe_reasoning?(_), do: false
  # Control fields may occur on the initial call or a later argument delta.
  # Validate every occurrence before the stock decoder sees any of the frame.
  defp safe_tool_controls?(choices) when is_list(choices) do
    Enum.all?(choices, fn
      %{"delta" => %{"tool_calls" => calls}} when is_list(calls) ->
        Enum.all?(calls, fn
          call when is_map(call) ->
            function = Map.get(call, "function", %{})

            is_map(function) and safe_tool_identifier?(call["id"], 256) and
              safe_tool_identifier?(function["name"], 128) and
              (is_nil(call["index"]) or
                 (is_integer(call["index"]) and call["index"] >= 0 and call["index"] < 1024)) and
              call["type"] in [nil, "function"]

          _ ->
            false
        end)

      %{"delta" => %{"tool_calls" => nil}} ->
        true

      %{"delta" => %{"tool_calls" => _}} ->
        false

      _ ->
        true
    end)
  end

  defp safe_tool_controls?(_), do: true

  defp safe_tool_identifier?(nil, _max), do: true

  defp safe_tool_identifier?(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    Regex.match?(~r/\A[A-Za-z0-9_.:\/+\-=]+\z/, value) and
      H.Credentials.sanitize(value) == value and not contains_key?(value)
  end

  defp safe_tool_identifier?(_, _), do: false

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
  defp receive_chunks({ref, decoder, status} = state, timeout) do
    receive do
      {^ref, {:status, code}} when code in 200..299 ->
        {[], state}

      {^ref, {:status, code}} ->
        {[], {ref, decoder, code}}

      {^ref, {:headers, headers}} when is_integer(status) ->
        {[{:error, {:openrouter_http_status, status, retry_after_ms(headers)}}], state}

      {^ref, {:headers, _}} ->
        {[], state}

      {^ref, {:data, _}} when is_integer(status) ->
        {[{:error, {:openrouter_http_status, status, nil}}], state}

      {^ref, {:data, bytes}} ->
        case Decoder.decode(bytes, decoder) do
          {:ok, chunks, _, decoder} -> {chunks, {ref, decoder, status}}
          {:error, _, _} -> {[{:error, :openrouter_stream_failed}], state}
        end

      {^ref, :done} when is_integer(status) ->
        {[{:error, {:openrouter_http_status, status, nil}}], state}

      {^ref, :done} ->
        {chunks, _, decoder} = Decoder.flush_protocol(decoder)
        # ReqLLM's protocol terminal flag recognizes [DONE] independently of our
        # finish check and misses a terminal usage chunk produced by the flush.
        terminal? = Enum.any?(chunks, &Decoder.terminal_chunk?/1)
        tail = if terminal?, do: [], else: [{:error, :openrouter_stream_interrupted}]
        {chunks ++ tail, {ref, decoder, status}}

      {^ref, {:error, _}} when is_integer(status) ->
        {[{:error, {:openrouter_http_status, status, nil}}], state}

      {^ref, {:error, _}} ->
        {[{:error, :openrouter_transport_failed}], state}
    after
      timeout ->
        reason = if is_integer(status), do: {:openrouter_http_status, status, nil}, else: :timeout
        {[{:error, reason}], state}
    end
  rescue
    _ -> {[{:error, :openrouter_stream_failed}], state}
  end

  # Only a bounded numeric delay crosses the transport boundary, never headers.
  defp retry_after_ms(headers) do
    case for({name, value} <- headers, String.downcase(name) == "retry-after", do: value) do
      [value] when is_binary(value) and byte_size(value) <= 128 ->
        case Req.Response.get_retry_after(Req.Response.new(headers: [{"retry-after", value}])) do
          ms when is_integer(ms) and ms >= 0 -> min(ms, 86_400_000)
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end
end
