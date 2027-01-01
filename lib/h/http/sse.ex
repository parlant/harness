defmodule H.HTTP.SSE do
  @moduledoc """
  Chunked Server-Sent Events (`text/event-stream`) transport loop.

  Handles:
    * Optional `Last-Event-ID` header / `last_event_id` query parameter parsing.
    * Initial atomic `snapshot` or missed `commit` ring replay.
    * Zero-copy `ProcBin` `{:commit_frame, seq, bin}` and ID-less `{:ephemeral_frame, bin}` streaming.
    * Bounded slow-client backpressure via mailbox drain and fresh `snapshot` replacement.
    * Periodic `: keepalive` comments and clean exit on socket write error or `{:close_sse, reason}`.
  """

  import Plug.Conn

  @default_keepalive_ms 15_000
  @default_max_queue_len 128
  @default_max_queue_bytes 2_097_152

  @doc """
  Subscribes the current request process to catalog session events via `daemon`
  and streams initial `snapshot` + live `catalog` SSE frames until the client
  disconnects or `{:close_sse, reason}` is received.
  """
  @spec stream_sessions(Plug.Conn.t(), keyword()) :: Plug.Conn.t()
  def stream_sessions(conn, opts \\ []) do
    daemon = Keyword.get(opts, :daemon, H.Daemon)
    daemon_opts = Keyword.get(opts, :daemon_opts, [])

    case apply(daemon, :subscribe_sessions, [self(), daemon_opts]) do
      {:ok, {:snapshot, seq, bin}} ->
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> put_resp_header("x-accel-buffering", "no")
          |> send_chunked(200)

        state = %{
          daemon: daemon,
          daemon_opts: daemon_opts,
          keepalive_ms: Keyword.get(opts, :sse_keepalive_ms, @default_keepalive_ms),
          max_queue_len: Keyword.get(opts, :sse_max_queue_len, @default_max_queue_len),
          max_queue_bytes: Keyword.get(opts, :sse_max_queue_bytes, @default_max_queue_bytes),
          last_sent_seq: seq
        }

        drain_catalog_frames(seq)

        case chunk(conn, snapshot_frame(seq, bin)) do
          {:ok, conn} -> sessions_loop(conn, state)
          {:error, _reason} -> conn
        end

      {:error, _} ->
        send_json(conn, 503, %{"error" => "catalog unavailable"})
    end
  end

  @doc """
  Subscribes the current request process to `workbench_id` events via `daemon`
  and streams initial `snapshot` + live `workbench` SSE frames until the client
  disconnects or `{:close_sse, reason}` is received.
  """
  @spec stream_workbench(Plug.Conn.t(), String.t(), keyword()) :: Plug.Conn.t()
  def stream_workbench(conn, workbench_id, opts \\ []) do
    daemon = Keyword.get(opts, :daemon, H.Daemon)
    daemon_opts = Keyword.get(opts, :daemon_opts, [])

    case apply(daemon, :subscribe_workbench, [workbench_id, self(), daemon_opts]) do
      {:ok, {:snapshot, seq, bin}} ->
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> put_resp_header("x-accel-buffering", "no")
          |> send_chunked(200)

        state = %{
          workbench_id: workbench_id,
          daemon: daemon,
          daemon_opts: daemon_opts,
          keepalive_ms: Keyword.get(opts, :sse_keepalive_ms, @default_keepalive_ms),
          max_queue_len: Keyword.get(opts, :sse_max_queue_len, @default_max_queue_len),
          max_queue_bytes: Keyword.get(opts, :sse_max_queue_bytes, @default_max_queue_bytes),
          last_sent_seq: seq
        }

        drain_workbench_frames(workbench_id, seq)

        case chunk(conn, snapshot_frame(seq, bin)) do
          {:ok, conn} -> workbench_loop(conn, state)
          {:error, _reason} -> conn
        end

      {:error, {:bad_request, msg}} ->
        send_json(conn, 422, %{"error" => msg})

      {:error, _} ->
        send_json(conn, 503, %{"error" => "workbench unavailable"})
    end
  end

  @doc """
  Subscribes the current request process to `(sid, cid)` via `daemon` and streams
  SSE frames until the client disconnects or `{:close_sse, reason}` is received.
  """
  @spec stream(Plug.Conn.t(), String.t(), String.t(), keyword()) :: Plug.Conn.t()
  def stream(conn, sid, cid, opts \\ []) do
    conn = fetch_query_params(conn)
    daemon = Keyword.get(opts, :daemon, H.Daemon)
    daemon_opts = Keyword.get(opts, :daemon_opts, [])
    last_event_id = parse_last_event_id(conn)

    case apply(daemon, :subscribe_conversation, [sid, cid, self(), last_event_id, daemon_opts]) do
      {:ok, initial} ->
        conn =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> put_resp_header("x-accel-buffering", "no")
          |> send_chunked(200)

        state = %{
          sid: sid,
          cid: cid,
          daemon: daemon,
          daemon_opts: daemon_opts,
          keepalive_ms: Keyword.get(opts, :sse_keepalive_ms, @default_keepalive_ms),
          max_queue_len: Keyword.get(opts, :sse_max_queue_len, @default_max_queue_len),
          max_queue_bytes: Keyword.get(opts, :sse_max_queue_bytes, @default_max_queue_bytes),
          last_sent_seq: last_event_id
        }

        case emit_initial(conn, initial, state.last_sent_seq) do
          {:ok, conn, last_seq} ->
            loop(conn, %{state | last_sent_seq: last_seq})

          {:error, conn} ->
            conn
        end

      {:error, :not_found} ->
        send_json(conn, 404, %{"error" => "not found"})

      {:error, {:bad_request, msg}} ->
        send_json(conn, 422, %{"error" => msg})

      {:error, _} ->
        send_json(conn, 503, %{"error" => "session unavailable"})
    end
  end

  defp parse_last_event_id(conn) do
    raw =
      case get_req_header(conn, "last-event-id") do
        [val | _] -> val
        [] -> conn.query_params["last_event_id"]
      end

    parse_non_neg_int(raw)
  end

  defp parse_non_neg_int(val) when is_binary(val) do
    trimmed = String.trim(val)

    if Regex.match?(~r/^\d+$/, trimmed) do
      String.to_integer(trimmed)
    else
      nil
    end
  end

  defp parse_non_neg_int(_), do: nil

  defp emit_initial(conn, {:snapshot, seq, bin}, _last_seq) do
    case chunk(conn, snapshot_frame(seq, bin)) do
      {:ok, conn} -> {:ok, conn, seq}
      {:error, _reason} -> {:error, conn}
    end
  end

  defp emit_initial(conn, {:replay, frames}, last_seq) when is_list(frames) do
    Enum.reduce_while(frames, {:ok, conn, last_seq}, fn {seq, bin}, {:ok, acc_conn, acc_seq} ->
      if is_integer(acc_seq) and seq <= acc_seq do
        {:cont, {:ok, acc_conn, acc_seq}}
      else
        case chunk(acc_conn, commit_frame(seq, bin)) do
          {:ok, next_conn} -> {:cont, {:ok, next_conn, seq}}
          {:error, _reason} -> {:halt, {:error, acc_conn}}
        end
      end
    end)
  end

  defp loop(conn, state) do
    receive do
      {:commit_frame, seq, bin} ->
        if queue_overflow?(state.max_queue_len, state.max_queue_bytes) do
          resnapshot(conn, state)
        else
          send_commit(conn, seq, bin, state)
        end

      {:ephemeral_frame, bin} ->
        if queue_overflow?(state.max_queue_len, state.max_queue_bytes) do
          resnapshot(conn, state)
        else
          send_ephemeral(conn, bin, state)
        end

      {:close_sse, _reason} ->
        conn

      {:EXIT, from, reason}
      when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
        # Re-send EXIT with the original supervisor pid so ThousandIsland's
        # GenServer loop handles the shutdown signal as soon as conn returns.
        send(self(), {:EXIT, from, reason})
        conn
    after
      state.keepalive_ms ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> loop(conn, state)
          {:error, _reason} -> conn
        end
    end
  end

  defp send_commit(conn, seq, bin, state) do
    if is_integer(state.last_sent_seq) and seq <= state.last_sent_seq do
      loop(conn, state)
    else
      case chunk(conn, commit_frame(seq, bin)) do
        {:ok, conn} -> loop(conn, %{state | last_sent_seq: seq})
        {:error, _reason} -> conn
      end
    end
  end

  defp send_ephemeral(conn, bin, state) do
    case chunk(conn, ["event: ephemeral\ndata: ", bin, "\n\n"]) do
      {:ok, conn} -> loop(conn, state)
      {:error, _reason} -> conn
    end
  end

  defp resnapshot(conn, state) do
    drain_frames(nil)

    case apply(state.daemon, :subscribe_conversation, [
           state.sid,
           state.cid,
           self(),
           nil,
           state.daemon_opts
         ]) do
      {:ok, {:snapshot, seq, _bin} = initial} ->
        drain_frames(seq)

        case emit_initial(conn, initial, state.last_sent_seq) do
          {:ok, conn, last_seq} -> loop(conn, %{state | last_sent_seq: last_seq})
          {:error, conn} -> conn
        end

      {:ok, initial} ->
        case emit_initial(conn, initial, state.last_sent_seq) do
          {:ok, conn, last_seq} -> loop(conn, %{state | last_sent_seq: last_seq})
          {:error, conn} -> conn
        end

      {:error, _reason} ->
        conn
    end
  end

  defp drain_frames(max_seq) do
    receive do
      {:commit_frame, seq, _} when is_nil(max_seq) or seq <= max_seq ->
        drain_frames(max_seq)

      {:ephemeral_frame, _} when is_nil(max_seq) ->
        drain_frames(max_seq)
    after
      0 -> :ok
    end
  end

  defp sessions_loop(conn, state) do
    receive do
      {:catalog_frame, seq, bin} ->
        if queue_overflow?(state.max_queue_len, state.max_queue_bytes) do
          resnapshot_sessions(conn, state)
        else
          send_catalog(conn, seq, bin, state)
        end

      {:close_sse, _reason} ->
        conn

      {:EXIT, from, reason}
      when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
        send(self(), {:EXIT, from, reason})
        conn
    after
      state.keepalive_ms ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> sessions_loop(conn, state)
          {:error, _reason} -> conn
        end
    end
  end

  defp send_catalog(conn, seq, bin, state) do
    if is_integer(state.last_sent_seq) and seq <= state.last_sent_seq do
      sessions_loop(conn, state)
    else
      case chunk(conn, catalog_frame(seq, bin)) do
        {:ok, conn} -> sessions_loop(conn, %{state | last_sent_seq: seq})
        {:error, _reason} -> conn
      end
    end
  end

  defp resnapshot_sessions(conn, state) do
    drain_catalog_frames(nil)

    case apply(state.daemon, :subscribe_sessions, [self(), state.daemon_opts]) do
      {:ok, {:snapshot, seq, bin}} ->
        drain_catalog_frames(seq)

        case chunk(conn, snapshot_frame(seq, bin)) do
          {:ok, conn} -> sessions_loop(conn, %{state | last_sent_seq: seq})
          {:error, _reason} -> conn
        end

      {:error, _reason} ->
        conn
    end
  end

  defp drain_catalog_frames(max_seq) do
    receive do
      {:catalog_frame, seq, _} when is_nil(max_seq) or seq <= max_seq ->
        drain_catalog_frames(max_seq)
    after
      0 -> :ok
    end
  end

  defp workbench_loop(conn, %{workbench_id: wb_id} = state) do
    receive do
      {:workbench_frame, ^wb_id, seq, bin} ->
        if queue_overflow?(state.max_queue_len, state.max_queue_bytes) do
          resnapshot_workbench(conn, state)
        else
          send_workbench(conn, seq, bin, state)
        end

      {:close_sse, _reason} ->
        conn

      {:EXIT, from, reason}
      when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
        send(self(), {:EXIT, from, reason})
        conn
    after
      state.keepalive_ms ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> workbench_loop(conn, state)
          {:error, _reason} -> conn
        end
    end
  end

  defp send_workbench(conn, seq, bin, state) do
    if is_integer(state.last_sent_seq) and seq <= state.last_sent_seq do
      workbench_loop(conn, state)
    else
      case chunk(conn, workbench_frame(seq, bin)) do
        {:ok, conn} -> workbench_loop(conn, %{state | last_sent_seq: seq})
        {:error, _reason} -> conn
      end
    end
  end

  defp resnapshot_workbench(conn, state) do
    drain_workbench_frames(state.workbench_id, nil)

    case apply(state.daemon, :subscribe_workbench, [
           state.workbench_id,
           self(),
           state.daemon_opts
         ]) do
      {:ok, {:snapshot, seq, bin}} ->
        drain_workbench_frames(state.workbench_id, seq)

        case chunk(conn, snapshot_frame(seq, bin)) do
          {:ok, conn} -> workbench_loop(conn, %{state | last_sent_seq: seq})
          {:error, _reason} -> conn
        end

      {:error, _reason} ->
        conn
    end
  end

  defp drain_workbench_frames(wb_id, max_seq) do
    receive do
      {:workbench_frame, ^wb_id, seq, _} when is_nil(max_seq) or seq <= max_seq ->
        drain_workbench_frames(wb_id, max_seq)
    after
      0 -> :ok
    end
  end

  defp queue_overflow?(max_len, max_bytes) do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, 0} ->
        false

      {:message_queue_len, qlen} when qlen > max_len ->
        true

      {:message_queue_len, _qlen} ->
        # Use a second length check in case a producer filled the mailbox
        # between samples. Only sum frame payload sizes, never term sizes.
        case Process.info(self(), [:message_queue_len, :messages]) do
          [message_queue_len: len, messages: messages] ->
            len > max_len or bytes_overflow?(messages, max_bytes)
        end

      _ ->
        false
    end
  end

  # Binary payloads can live off heap; process memory is neither a byte count
  # of this backlog nor evidence that there is a backlog at all.
  defp bytes_overflow?(_, remaining) when remaining < 0, do: true
  defp bytes_overflow?([], _remaining), do: false

  defp bytes_overflow?([message | rest], remaining) do
    size =
      case message do
        {:commit_frame, _, bin} -> byte_size(bin)
        {:catalog_frame, _, bin} -> byte_size(bin)
        {:workbench_frame, _, _, bin} -> byte_size(bin)
        {:ephemeral_frame, bin} -> byte_size(bin)
        _ -> 0
      end

    bytes_overflow?(rest, remaining - size)
  end

  defp snapshot_frame(seq, bin) do
    ["id: ", Integer.to_string(seq), "\nevent: snapshot\ndata: ", bin, "\n\n"]
  end

  defp commit_frame(seq, bin) do
    ["id: ", Integer.to_string(seq), "\nevent: commit\ndata: ", bin, "\n\n"]
  end

  defp catalog_frame(seq, bin) do
    ["id: ", Integer.to_string(seq), "\nevent: catalog\ndata: ", bin, "\n\n"]
  end

  defp workbench_frame(seq, bin) do
    ["id: ", Integer.to_string(seq), "\nevent: workbench\ndata: ", bin, "\n\n"]
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(payload))
  end
end
