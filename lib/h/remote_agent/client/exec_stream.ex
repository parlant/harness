defmodule H.RemoteAgent.Client.ExecStream do
  @moduledoc false

  alias H.RemoteAgent.{Client, Wire}

  @enforce_keys [:client, :resp, :async, :fence]
  defstruct [
    :client,
    :resp,
    :async,
    :fence,
    :abort_ref,
    :on_output,
    :heartbeat_pid,
    buffer: ""
  ]

  def run(req_opts, %{
        client: client,
        fence: fence,
        lease_ms: lease_ms,
        heartbeat_ms: heartbeat_ms,
        abort_ref: abort_ref,
        on_output: on_output
      }) do
    case Req.post(req_opts) do
      {:ok, %Req.Response{status: 200, body: %Req.Response.Async{} = async} = resp} ->
        heartbeat_pid = spawn_heartbeat_loop(client, fence, lease_ms, heartbeat_ms)

        stream = %__MODULE__{
          client: client,
          resp: resp,
          async: async,
          fence: fence,
          abort_ref: abort_ref,
          on_output: on_output,
          heartbeat_pid: heartbeat_pid,
          buffer: ""
        }

        try do
          stream_loop(stream)
        after
          stop_heartbeat_loop(heartbeat_pid)
          Req.cancel_async_response(resp)
        end

      {:ok, %Req.Response{status: status, body: %Req.Response.Async{} = async} = resp} ->
        body =
          try do
            collect_async_body(resp, async, "")
          after
            Req.cancel_async_response(resp)
          end

        Wire.decode_http_error(status, body)

      {:ok, %Req.Response{status: status, body: body}} ->
        Wire.decode_http_error(status, body)

      {:error, reason} ->
        {:error, {:agent_down, reason}}
    end
  end

  @doc false
  def heartbeat_loop(parent, client, fence, lease_ms, interval) do
    parent_mon = Process.monitor(parent)

    heartbeat_tick(
      %{client: client, fence: fence, lease_ms: lease_ms, interval: interval},
      parent_mon
    )
  end

  defp stream_loop(
         %__MODULE__{
           resp: resp,
           async: %Req.Response.Async{ref: ref},
           abort_ref: abort_ref
         } = stream
       ) do
    receive do
      {:abort_exec, ^abort_ref} when not is_nil(abort_ref) ->
        stop_heartbeat_loop(stream.heartbeat_pid)

        # Send abort asynchronously so we keep draining the stream in the calling
        # process, avoiding mailbox deadlock if the server flushes trailing chunks
        # before sending the terminal frame and replying to POST /v1/exec/abort.
        Task.start(Client, :abort, [stream.client, stream.fence])

        stream_loop(%{stream | abort_ref: nil, heartbeat_pid: nil})

      {^ref, _} = msg ->
        case Req.parse_message(resp, msg) do
          {:ok, parts} ->
            handle_stream_parts(parts, stream)

          {:error, reason} ->
            Req.cancel_async_response(resp)
            {:error, {:agent_down, reason}}
        end
    end
  end

  defp handle_stream_parts([], stream), do: stream_loop(stream)

  defp handle_stream_parts([{:data, chunk} | rest], stream) do
    case consume_ndjson_lines(stream.buffer <> chunk, stream.on_output) do
      {:done, result} ->
        Req.cancel_async_response(stream.resp)
        result

      {:cont, next_buffer} ->
        handle_stream_parts(rest, %{stream | buffer: next_buffer})
    end
  end

  defp handle_stream_parts([:done | _rest], stream) do
    case consume_ndjson_lines(stream.buffer <> "\n", stream.on_output) do
      {:done, result} -> result
      {:cont, _} -> {:error, {:agent_down, :stream_closed}}
    end
  end

  defp handle_stream_parts([_other | rest], stream) do
    handle_stream_parts(rest, stream)
  end

  defp consume_ndjson_lines(buffer, on_output) do
    case :binary.split(buffer, "\n") do
      [line, rest] ->
        trimmed = String.trim(line)

        if trimmed == "" do
          consume_ndjson_lines(rest, on_output)
        else
          decode_stream_frame(trimmed, rest, on_output)
        end

      [_incomplete] ->
        {:cont, buffer}
    end
  end

  defp decode_stream_frame(trimmed, rest, on_output) do
    case JSON.decode(trimmed) do
      {:ok, %{"type" => "output", "data_b64" => b64}} when is_binary(b64) ->
        case Base.decode64(b64) do
          {:ok, bytes} ->
            if is_function(on_output, 1) and bytes != "", do: on_output.(bytes)
            consume_ndjson_lines(rest, on_output)

          :error ->
            {:done, {:error, :invalid_base64}}
        end

      {:ok, %{"type" => "result", "result" => res_map}} when is_map(res_map) ->
        {:done, Wire.decode_exec_result(res_map)}

      {:ok, %{"type" => "error", "error" => err_payload}} ->
        {:done, Wire.decode_exec_error(err_payload)}

      {:ok, other} ->
        {:done, {:error, {:invalid_stream_frame, other}}}

      {:error, reason} ->
        {:done, {:error, {:invalid_stream_frame, reason}}}
    end
  end

  defp collect_async_body(resp, %Req.Response.Async{ref: ref} = async, acc) do
    receive do
      {^ref, _} = msg ->
        case Req.parse_message(resp, msg) do
          {:ok, parts} ->
            parts
            |> Enum.reduce_while(acc, fn
              {:data, chunk}, buf -> {:cont, buf <> chunk}
              :done, buf -> {:halt, {:done, buf}}
              _, buf -> {:cont, buf}
            end)
            |> case do
              {:done, body} -> body
              next_acc -> collect_async_body(resp, async, next_acc)
            end

          {:error, _reason} ->
            acc
        end
    after
      2_000 ->
        Req.cancel_async_response(resp)
        acc
    end
  end

  defp spawn_heartbeat_loop(_client, _fence, nil, _heartbeat_ms), do: nil

  defp spawn_heartbeat_loop(client, fence, lease_ms, heartbeat_ms) do
    interval = max(10, min(heartbeat_ms, max(10, div(lease_ms, 2))))
    parent = self()
    spawn(__MODULE__, :heartbeat_loop, [parent, client, fence, lease_ms, interval])
  end

  defp heartbeat_tick(hb, parent_mon) do
    receive do
      :stop ->
        Process.demonitor(parent_mon, [:flush])
        :ok

      {:DOWN, ^parent_mon, :process, _pid, _reason} ->
        :ok
    after
      hb.interval ->
        _ = Client.renew_lease(hb.client, hb.fence, hb.lease_ms)
        heartbeat_tick(hb, parent_mon)
    end
  end

  defp stop_heartbeat_loop(nil), do: :ok

  defp stop_heartbeat_loop(pid) when is_pid(pid) do
    send(pid, :stop)
    :ok
  end
end
