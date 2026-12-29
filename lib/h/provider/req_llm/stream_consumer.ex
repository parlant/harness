defmodule H.Provider.ReqLLM.StreamConsumer do
  @moduledoc false

  alias H.Credentials
  alias H.Provider.ReqLLM.{Catalog, CodexPool, Errors}
  alias ReqLLM.{StreamEvent, StreamResponse}
  alias ReqLLM.StreamResponse.MetadataHandle

  @drop_meta_keys [
    :status,
    "status",
    :error_code,
    "error_code",
    :finish_reason,
    "finish_reason",
    :finish_reason_raw,
    "finish_reason_raw",
    :finish_message,
    "finish_message",
    :request_id,
    "request_id",
    :response_id,
    "response_id",
    :error,
    "error"
  ]

  @spec consume_stream(term(), LLMDB.Model.t(), map(), (H.Provider.stream_event() -> any())) ::
          {:ok, H.Provider.assistant_response()}
          | {:cancelled, %{partial_content: [map()], usage: map()}}
          | {:error, term()}
  def consume_stream(%StreamResponse{} = stream_resp, model, config, emit) do
    parent = self()
    watcher_ref = make_ref()

    {watcher, watcher_mon} =
      :erlang.spawn_opt(
        H.Provider.ReqLLM,
        :stream_close_watcher,
        [parent, watcher_ref, stream_resp],
        [:monitor]
      )

    receive do
      {:watcher_armed, ^watcher_ref} ->
        Process.demonitor(watcher_mon, [:flush])
        :ok

      {:DOWN, ^watcher_mon, :process, ^watcher, _reason} ->
        :ok
    end

    try do
      terminal_policy =
        if config[:managed_codex] == true, do: :require_terminal, else: :allow_stream_end

      result =
        run_event_loop(
          StreamResponse.events(stream_resp),
          model,
          emit,
          terminal_policy,
          stream_resp.metadata_handle
        )

      case result do
        {:ok, response}
        when model.provider == :openrouter or
               (model.provider == :openai_codex and not is_map_key(config, :managed_codex)) ->
          case safe_await_metadata(stream_resp.metadata_handle) do
            %{reasoning_details: [_ | _] = details} ->
              {:ok, Map.put(response, :reasoning_details, Credentials.sanitize(details))}

            _ ->
              result
          end

        {:ok, %{finish_reason: reason} = response}
        when terminal_policy == :require_terminal and
               reason not in ["stop", "tool_calls", "length", "content_filter"] ->
          case safe_await_metadata(stream_resp.metadata_handle, 500) do
            %{} = map ->
              merged =
                response.provider_meta
                |> Map.merge(pick_drop_meta(map))
                |> safe_event_meta()

              {:ok, %{response | provider_meta: merged}}

            _ ->
              result
          end

        _ ->
          result
      end
    after
      send(watcher, {:done, watcher_ref})
      safe_close_stream(stream_resp)
    end
  end

  def consume_stream(event_stream, model, config, emit) do
    terminal_policy =
      if config[:managed_codex] == true, do: :require_terminal, else: :allow_stream_end

    try do
      run_event_loop(event_stream, model, emit, terminal_policy)
    after
      case Map.get(config, :close_fn) do
        fun when is_function(fun, 0) -> fun.()
        _ -> :ok
      end
    end
  end

  @spec stream_close_watcher(pid(), reference(), StreamResponse.t()) :: :ok
  def stream_close_watcher(parent, watcher_ref, stream_resp) do
    mon = Process.monitor(parent)
    send(parent, {:watcher_armed, watcher_ref})

    receive do
      {:done, ^watcher_ref} ->
        Process.demonitor(mon, [:flush])
        :ok

      {:DOWN, ^mon, :process, ^parent, _reason} ->
        receive do
          {:done, ^watcher_ref} -> :ok
        after
          0 -> safe_close_stream(stream_resp)
        end
    end
  end

  defp safe_await_metadata(handle, timeout \\ 5_000)

  defp safe_await_metadata(handle, timeout) when is_pid(handle) do
    MetadataHandle.await(handle, timeout)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_await_metadata(_, _timeout), do: nil

  defp safe_close_stream(%StreamResponse{} = stream_resp) do
    StreamResponse.close(stream_resp)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp run_event_loop(events, model, emit, terminal_policy, metadata_handle \\ nil)
       when terminal_policy in [:require_terminal, :allow_stream_end] do
    require_terminal = terminal_policy == :require_terminal

    init = %{
      model: model,
      blocks: [],
      current_block: nil,
      tool_calls: [],
      tool_index_map: %{},
      usage: %{},
      finish_reason: "stop",
      provider_meta: %{},
      terminal: nil,
      managed_codex: require_terminal,
      observed?: false,
      metadata_handle: metadata_handle
    }

    acc =
      Enum.reduce_while(events, init, fn %StreamEvent{} = event, acc ->
        acc =
          if event.type in [:start, :error, :provider_event],
            do: acc,
            else: %{acc | observed?: true}

        case handle_event(event, acc, emit) do
          {:halt, final_acc} -> {:halt, final_acc}
          {:cont, next_acc} -> {:cont, next_acc}
        end
      end)

    if require_terminal and is_nil(acc.terminal) do
      CodexPool.log_transient_error(:missing_terminal_event, %{
        stage: :stream_eof,
        model: model.id,
        observed?: acc.observed?,
        meta: managed_codex_drop_meta(acc, %{})
      })

      {:error, :missing_terminal_event}
    else
      finalize_stream_acc(acc)
    end
  end

  defp handle_event(%StreamEvent{type: :start, data: data}, acc, emit) do
    provider = Catalog.get_nested(data, [:model, :provider]) || acc.model.provider
    model_id = Catalog.get_nested(data, [:model, :id]) || acc.model.id

    emit.(%{
      type: :start,
      provider: to_string(provider),
      model: to_string(model_id)
    })

    {:cont, acc}
  end

  defp handle_event(%StreamEvent{type: :reasoning_delta, data: data, metadata: meta}, acc, emit) do
    text = if is_binary(data), do: data, else: ""
    meta = safe_event_meta(meta)

    emit.(%{type: :thinking_delta, text: text, metadata: meta})
    {:cont, append_thinking_delta(acc, text, meta)}
  end

  defp handle_event(%StreamEvent{type: :text_delta, data: data, metadata: meta}, acc, emit) do
    text = if is_binary(data), do: data, else: ""
    meta = safe_event_meta(meta)

    emit.(%{type: :text_delta, text: text, metadata: meta})
    {:cont, append_text_delta(acc, text, meta)}
  end

  defp handle_event(%StreamEvent{type: :tool_call_start, data: data}, acc, emit)
       when is_map(data) do
    index = Map.get(data, :index) || Map.get(data, "index") || 0
    id = Map.get(data, :id) || Map.get(data, "id") || "call_#{index}"
    name = Map.get(data, :name) || Map.get(data, "name")

    tool_index_map = Map.put(acc.tool_index_map, index, %{id: id, name: name})
    emit.(%{type: :tool_call_delta, id: id, name: name, args_delta: ""})
    {:cont, %{acc | tool_index_map: tool_index_map}}
  end

  defp handle_event(%StreamEvent{type: :tool_call_delta, data: data}, acc, emit)
       when is_map(data) do
    index = Map.get(data, :index) || Map.get(data, "index") || 0
    known = Map.get(acc.tool_index_map, index, %{})

    id = Map.get(data, :id) || Map.get(data, "id") || Map.get(known, :id) || "call_#{index}"
    name = Map.get(data, :name) || Map.get(data, "name") || Map.get(known, :name)

    args_delta =
      Map.get(data, :fragment) ||
        Map.get(data, "fragment") ||
        Map.get(data, :args_delta) ||
        Map.get(data, "args_delta") ||
        ""

    emit.(%{type: :tool_call_delta, id: id, name: name, args_delta: args_delta})
    {:cont, acc}
  end

  defp handle_event(%StreamEvent{type: :tool_call, data: data}, acc, _emit) when is_map(data) do
    tool_call =
      %{
        id: Map.get(data, :id) || Map.get(data, "id"),
        name: Map.get(data, :name) || Map.get(data, "name"),
        arguments: normalize_arguments(Map.get(data, :arguments) || Map.get(data, "arguments"))
      }
      |> maybe_put_tool_metadata(Map.get(data, :metadata) || Map.get(data, "metadata"))

    {:cont, %{acc | tool_calls: [tool_call | acc.tool_calls]}}
  end

  defp handle_event(%StreamEvent{type: :usage, data: usage}, acc, emit) when is_map(usage) do
    normalized = usage |> Credentials.sanitize() |> compact_usage()
    normalized = openrouter_usage(normalized, acc)
    emit.(%{type: :usage, usage: normalized})
    {:cont, %{acc | usage: normalized}}
  end

  defp handle_event(
         %StreamEvent{type: :provider_event, data: data},
         %{model: %{provider: :openrouter}} = acc,
         _emit
       )
       when is_map(data) do
    facts = Map.take(data, [:openrouter_returned_model, :openrouter_reported_cost])
    {:cont, %{acc | provider_meta: Map.merge(acc.provider_meta, facts)}}
  end

  defp handle_event(%StreamEvent{type: :provider_event, data: data}, acc, _emit) do
    provider_meta =
      case data do
        %{} = map ->
          acc.provider_meta
          |> Map.merge(Credentials.sanitize(map))
          |> compact_provider_meta()

        _ ->
          acc.provider_meta
      end

    {:cont, %{acc | provider_meta: provider_meta}}
  end

  defp handle_event(%StreamEvent{type: :finish, data: data, metadata: meta}, acc, _emit) do
    finish_reason = normalize_finish_reason(data)

    provider_meta =
      acc.provider_meta
      |> Map.merge(safe_event_meta(meta))
      |> compact_provider_meta()

    {:halt, %{acc | finish_reason: finish_reason, provider_meta: provider_meta, terminal: :ok}}
  end

  defp handle_event(%StreamEvent{type: :cancelled}, acc, _emit) do
    {:halt, %{acc | terminal: :cancelled}}
  end

  defp handle_event(%StreamEvent{type: :error, data: error, metadata: meta}, acc, _emit) do
    enriched_error =
      case error do
        %{finish_reason: _} = map when is_map(meta) and map_size(meta) > 0 ->
          Map.put_new(map, :provider_meta, Map.merge(acc.provider_meta, safe_event_meta(meta)))

        other ->
          other
      end

    error =
      case acc do
        %{managed_codex: true} ->
          CodexPool.classify_stream_error(enriched_error, %{
            stage: :stream_error,
            model: acc.model.id,
            observed?: acc.observed?,
            meta: managed_codex_drop_meta(acc, meta)
          })

        _ ->
          Errors.normalize_error(enriched_error)
      end

    {:halt, %{acc | terminal: {:error, error}}}
  end

  defp handle_event(%StreamEvent{}, acc, _emit), do: {:cont, acc}

  defp finalize_stream_acc(acc) do
    content = acc |> flush_current_block() |> Enum.reverse()
    tool_calls = Enum.reverse(acc.tool_calls)

    case acc.terminal do
      {:error, error_reason} ->
        {:error, error_reason}

      :cancelled ->
        {:cancelled, %{partial_content: content, usage: acc.usage}}

      _
      when acc.model.provider == :openrouter and tool_calls != [] and
             acc.finish_reason != "tool_calls" ->
        {:error,
         %{
           code: "provider_stream_error",
           message: "Model router did not complete its tool calls",
           retryable: false
         }}

      _ ->
        case empty_response_error(content, tool_calls, acc.finish_reason, acc.provider_meta) do
          {:error, _} = err ->
            err

          :ok ->
            {:ok,
             %{
               content: content,
               tool_calls: tool_calls,
               finish_reason: acc.finish_reason,
               usage: acc.usage,
               provider_meta: acc.provider_meta
             }}
        end
    end
  end

  defp empty_response_error(content, tool_calls, finish_reason, provider_meta) do
    has_output? =
      tool_calls != [] or
        Enum.any?(content, fn
          %{type: "text", text: text} when is_binary(text) -> String.trim(text) != ""
          %{type: "thinking"} -> false
          _ -> true
        end)

    cond do
      has_output? ->
        :ok

      finish_reason == "content_filter" ->
        raw_reason =
          Map.get(provider_meta, :finish_reason_raw) ||
            Map.get(provider_meta, "finish_reason_raw")

        finish_msg =
          Map.get(provider_meta, :finish_message) ||
            Map.get(provider_meta, "finish_message")

        message =
          cond do
            is_binary(finish_msg) and String.trim(finish_msg) != "" and is_binary(raw_reason) ->
              "#{raw_reason}: #{String.trim(finish_msg)}"

            is_binary(finish_msg) and String.trim(finish_msg) != "" ->
              String.trim(finish_msg)

            is_binary(raw_reason) and raw_reason != "" ->
              "Model output blocked by provider content filter (#{raw_reason})."

            true ->
              "Model output blocked by provider content filter."
          end

        {:error,
         %{
           code: "content_filter",
           message: Credentials.sanitize(message),
           retryable: false
         }}

      finish_reason in ["length", "max_tokens"] ->
        {:error,
         %{
           code: "empty_response",
           message: "Provider hit the output token limit without emitting a response.",
           retryable: false
         }}

      true ->
        raw_reason =
          Map.get(provider_meta, :finish_reason_raw) ||
            Map.get(provider_meta, "finish_reason_raw")

        finish_msg =
          Map.get(provider_meta, :finish_message) ||
            Map.get(provider_meta, "finish_message")

        detail =
          cond do
            is_binary(finish_msg) and String.trim(finish_msg) != "" ->
              " (#{String.trim(finish_msg)})"

            is_binary(raw_reason) and raw_reason != "" ->
              " (finish_reason: #{raw_reason})"

            finish_reason not in ["stop", nil, ""] ->
              " (finish_reason: #{finish_reason})"

            true ->
              ""
          end

        {:error,
         %{
           code: "empty_response",
           message:
             Credentials.sanitize(
               "Provider returned an empty response with no text or tool calls#{detail}"
             ),
           retryable: true
         }}
    end
  end

  # Content block accumulation

  defp append_thinking_delta(acc, text, meta) do
    sig = extract_signature(meta)

    case acc.current_block do
      %{type: "thinking", chunks: chunks} = block ->
        updated_meta = merge_block_meta(block.metadata, meta)
        updated_sig = block.signature || sig

        %{
          acc
          | current_block: %{
              block
              | chunks: [text | chunks],
                signature: updated_sig,
                metadata: updated_meta
            }
        }

      _other ->
        blocks = flush_current_block(acc)

        new_block = %{
          type: "thinking",
          chunks: [text],
          signature: sig,
          metadata: meta
        }

        %{acc | blocks: blocks, current_block: new_block}
    end
  end

  defp append_text_delta(acc, text, meta) do
    case acc.current_block do
      %{type: "text", chunks: chunks} = block ->
        updated_meta = merge_block_meta(block.metadata, meta)
        %{acc | current_block: %{block | chunks: [text | chunks], metadata: updated_meta}}

      _other ->
        blocks = flush_current_block(acc)
        new_block = %{type: "text", chunks: [text], metadata: meta}
        %{acc | blocks: blocks, current_block: new_block}
    end
  end

  defp flush_current_block(%{current_block: nil, blocks: blocks}), do: blocks

  defp flush_current_block(%{current_block: %{type: "thinking"} = block, blocks: blocks}) do
    text = block.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    part =
      %{type: "thinking", text: text}
      |> maybe_put_non_nil(:signature, block.signature)
      |> maybe_put_non_empty_map(:metadata, block.metadata)

    [part | blocks]
  end

  defp flush_current_block(%{current_block: %{type: "text"} = block, blocks: blocks}) do
    text = block.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    part =
      %{type: "text", text: text}
      |> maybe_put_non_empty_map(:metadata, block.metadata)

    [part | blocks]
  end

  defp normalize_finish_reason(%{finish_reason: reason}) when not is_nil(reason),
    do: to_string(reason)

  defp normalize_finish_reason(%{"finish_reason" => reason}) when not is_nil(reason),
    do: to_string(reason)

  defp normalize_finish_reason(_), do: "stop"

  defp normalize_arguments(args) when is_map(args), do: args

  defp normalize_arguments(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp normalize_arguments(_), do: %{}

  defp maybe_put_tool_metadata(tc, %{} = meta) when map_size(meta) > 0 do
    Map.put(tc, :metadata, Credentials.sanitize(meta))
  end

  defp maybe_put_tool_metadata(tc, _), do: tc

  defp extract_signature(meta) when is_map(meta) do
    Map.get(meta, :signature) ||
      Map.get(meta, "signature") ||
      Map.get(meta, :thought_signature) ||
      Map.get(meta, "thought_signature")
  end

  defp extract_signature(_), do: nil

  defp safe_event_meta(meta) when is_map(meta), do: Credentials.sanitize(meta)
  defp safe_event_meta(_), do: %{}

  defp managed_codex_drop_meta(acc, event_meta) do
    stream_meta =
      case safe_await_metadata(acc.metadata_handle, 500) do
        %{} = map -> pick_drop_meta(map)
        _ -> %{}
      end

    acc.provider_meta
    |> pick_drop_meta()
    |> Map.merge(stream_meta)
    |> Map.merge(pick_drop_meta(event_meta))
    |> safe_event_meta()
  end

  defp pick_drop_meta(%{} = map) do
    nested =
      case Map.get(map, :provider_meta) || Map.get(map, "provider_meta") do
        %{} = inner -> Map.take(inner, @drop_meta_keys)
        _ -> %{}
      end

    headers = Map.get(map, :headers) || Map.get(map, "headers")

    header_ids =
      %{}
      |> maybe_put_non_nil(:oai_request_id, header_value(headers, "x-oai-request-id"))
      |> maybe_put_non_nil(:cf_ray, header_value(headers, "cf-ray"))

    nested
    |> Map.merge(header_ids)
    |> Map.merge(Map.take(map, @drop_meta_keys))
  end

  defp pick_drop_meta(_), do: %{}

  defp header_value(headers, target) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == target, do: value

      _ ->
        nil
    end)
  end

  defp header_value(_, _), do: nil

  defp compact_provider_meta(meta) when is_map(meta) do
    nested =
      case Map.get(meta, :provider_meta) || Map.get(meta, "provider_meta") do
        %{} = inner ->
          Map.take(inner, [
            :finish_reason_raw,
            "finish_reason_raw",
            :finish_message,
            "finish_message"
          ])

        _ ->
          %{}
      end

    nested
    |> Map.merge(meta)
    |> Map.drop([
      :provider_meta,
      "provider_meta",
      :tools,
      "tools",
      :tool_usage,
      "tool_usage",
      :input_transformations,
      "input_transformations"
    ])
  end

  defp compact_provider_meta(other), do: other

  # Catalog pricing is an estimate for the requested model, not a charge for
  # a routed OpenRouter response. Do not present it as the provider's cost.
  defp openrouter_usage(usage, %{model: %{provider: :openrouter}, provider_meta: meta}) do
    usage =
      Map.drop(usage, [
        :cost,
        "cost",
        :total_cost,
        "total_cost",
        :input_cost,
        :output_cost,
        :reasoning_cost,
        :pricing
      ])

    case meta[:openrouter_reported_cost] do
      cost when is_number(cost) ->
        Map.merge(usage, %{
          cost: cost,
          total_cost: cost,
          pricing: %{status: :reported, currency: "USD", total: cost}
        })

      _ ->
        Map.put(usage, :pricing, %{status: :unknown})
    end
  end

  defp openrouter_usage(usage, _acc), do: usage

  defp compact_usage(usage) when is_map(usage) do
    case Map.get(usage, :cost) || Map.get(usage, "cost") do
      %{} = cost_map ->
        cleaned_cost = Map.drop(cost_map, [:line_items, "line_items"])

        if Map.has_key?(usage, :cost) do
          Map.put(usage, :cost, cleaned_cost)
        else
          Map.put(usage, "cost", cleaned_cost)
        end

      _ ->
        usage
    end
  end

  defp compact_usage(other), do: other

  defp merge_block_meta(left, right) when map_size(right) == 0, do: left
  defp merge_block_meta(left, right), do: Map.merge(left, right)

  defp maybe_put_non_nil(map, _key, nil), do: map
  defp maybe_put_non_nil(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_non_empty_map(map, _key, %{} = val) when map_size(val) == 0, do: map
  defp maybe_put_non_empty_map(map, key, %{} = val), do: Map.put(map, key, val)
end
