defmodule H.RemoteAgent.HTTP.Router do
  @moduledoc false
  use Plug.Router, copy_opts_to_assign: :remote_opts

  alias H.RemoteAgent

  plug(:auth_plug)
  plug(Plug.Head)
  plug(:match)
  plug(:dispatch)

  get "/v1/descriptor" do
    case safe_descriptor(agent(conn)) do
      {:ok, desc} -> send_json(conn, 200, desc)
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/bind_cwd" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <- optional_cwd_opts(params),
         {:ok, resolved} <- RemoteAgent.bind_cwd(agent, path, opts) do
      send_json(conn, 200, %{"cwd" => resolved})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/resolve_path" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <- optional_cwd_opts(params),
         {:ok, resolved} <- RemoteAgent.resolve_path(agent, path, opts) do
      send_json(conn, 200, %{"path" => resolved})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/canonical_path" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <- optional_cwd_opts(params),
         {:ok, resolved} <- RemoteAgent.canonical_path(agent, path, opts) do
      send_json(conn, 200, %{"path" => resolved})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/read_lines" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"offset", :offset, :integer},
             {"limit", :limit, :integer},
             {"max_bytes", :max_bytes, :integer},
             {"no_follow", :no_follow, :boolean}
           ]),
         {:ok, result} <- RemoteAgent.read_file_lines(agent, path, opts) do
      send_json(conn, 200, result)
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/read_bytes" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"max_bytes", :max_bytes, :integer},
             {"no_follow", :no_follow, :boolean}
           ]),
         {:ok, bytes} <- RemoteAgent.read_file_bytes(agent, path, opts) do
      send_json(conn, 200, %{"content_b64" => Base.encode64(bytes)})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/read_range" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"offset", :offset, :integer},
             {"max_bytes", :max_bytes, :integer},
             {"no_follow", :no_follow, :boolean}
           ]),
         {:ok, result} <- RemoteAgent.read_file_range(agent, path, opts) do
      send_json(conn, 200, %{
        "content_b64" => Base.encode64(result.bytes),
        "offset" => result.offset,
        "eof" => result.eof?
      })
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/write_file" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, content} <- decode_write_content(params),
         {:ok, opts} <- optional_cwd_opts(params),
         :ok <- RemoteAgent.write_file(agent, path, content, opts) do
      send_json(conn, 200, %{"ok" => true})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/list_dir" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"limit", :limit, :integer},
             {"cursor", :cursor, :integer},
             {"include_hidden", :include_hidden, :boolean},
             {"only_dirs", :only_dirs, :boolean},
             {"markers", :markers, :string_list}
           ]),
         {:ok, result} <- RemoteAgent.list_dir(agent, path, opts) do
      send_json(conn, 200, result)
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/fs/list_files" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, path} <- require_string(params, "path"),
         {:ok, opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"limit", :limit, :integer},
             {"max_bytes", :max_bytes, :integer},
             {"max_depth", :max_depth, :integer},
             {"max_scanned", :max_scanned, :integer},
             {"timeout_ms", :timeout_ms, :integer},
             {"include_hidden", :include_hidden, :boolean},
             {"include_dirs", :include_dirs, :boolean},
             {"exclude", :exclude, :string_list},
             {"query", :query, :string},
             {"no_follow", :no_follow, :boolean}
           ]),
         {:ok, result} <- RemoteAgent.list_files(agent, path, opts) do
      send_json(conn, 200, result)
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  get "/v1/exec/fences" do
    case safe_active_fences(agent(conn)) do
      {:ok, fences} ->
        send_json(conn, 200, %{"fences" => Enum.map(fences, &encode_fence/1)})

      {:error, reason} ->
        send_agent_error(conn, reason)
    end
  end

  post "/v1/exec/renew" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, fence} <- decode_fence(params["fence"]),
         {:ok, lease_ms} <- require_int(params, "lease_ms"),
         :ok <- RemoteAgent.renew_lease(agent, fence, lease_ms) do
      send_json(conn, 200, %{"ok" => true})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/exec/abort" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, fence} <- decode_fence(params["fence"]),
         :ok <- RemoteAgent.abort(agent, fence) do
      send_json(conn, 200, %{"ok" => true})
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  post "/v1/exec/stream" do
    agent = agent(conn)
    params = body(conn)

    with {:ok, command} <- decode_command(params["command"]),
         {:ok, exec_opts} <- decode_exec_opts(params) do
      stream_exec(conn, agent, command, exec_opts)
    else
      {:error, reason} -> send_agent_error(conn, reason)
    end
  end

  match _ do
    send_json(conn, 404, %{"error" => "not_found"})
  end

  # --- Streaming execution ---

  defp stream_exec(conn, agent, command, exec_opts) do
    case RemoteAgent.start_exec(agent, self(), command, exec_opts) do
      {:ok, agent_pid, op_ref, fence} ->
        agent_mon = Process.monitor(agent_pid)
        {sock_monitor, ti_socket} = arm_socket_disconnect(conn)

        conn =
          conn
          |> put_resp_content_type("application/x-ndjson")
          |> put_resp_header("x-accel-buffering", "no")
          |> send_chunked(200)

        try do
          stream_loop(conn, agent, agent_pid, agent_mon, op_ref, fence, sock_monitor, ti_socket)
        after
          if ti_socket, do: _ = ThousandIsland.Socket.setopts(ti_socket, active: false)
          Process.demonitor(agent_mon, [:flush])
        end

      {:error, reason} ->
        send_agent_error(conn, reason)
    end
  end

  defp stream_loop(conn, agent, agent_pid, agent_mon, op_ref, fence, sock_monitor, ti_socket) do
    receive do
      {:remote_exec_output, ^op_ref, chunk} ->
        frame = encode_ndjson(%{"type" => "output", "data_b64" => Base.encode64(chunk)})

        case chunk(conn, frame) do
          {:ok, next_conn} ->
            stream_loop(
              next_conn,
              agent,
              agent_pid,
              agent_mon,
              op_ref,
              fence,
              sock_monitor,
              ti_socket
            )

          {:error, _reason} ->
            _ = safe_abort(agent, fence)
            conn
        end

      {:remote_exec_result, ^op_ref, result} ->
        conn = drain_stream_output(conn, op_ref)
        frame = encode_terminal_frame(result)

        case chunk(conn, frame) do
          {:ok, next_conn} -> next_conn
          {:error, _reason} -> conn
        end

      {:tcp, raw_sock, _data} when raw_sock == sock_monitor ->
        # Re-arm active: :once if pipelined/unexpected bytes arrive, though HTTP/1.1 keeps socket quiet.
        if ti_socket, do: _ = ThousandIsland.Socket.setopts(ti_socket, active: :once)
        stream_loop(conn, agent, agent_pid, agent_mon, op_ref, fence, sock_monitor, ti_socket)

      {:ssl, raw_sock, _data} when raw_sock == sock_monitor ->
        if ti_socket, do: _ = ThousandIsland.Socket.setopts(ti_socket, active: :once)
        stream_loop(conn, agent, agent_pid, agent_mon, op_ref, fence, sock_monitor, ti_socket)

      {:tcp_closed, raw_sock} when raw_sock == sock_monitor ->
        _ = safe_abort(agent, fence)
        conn

      {:ssl_closed, raw_sock} when raw_sock == sock_monitor ->
        _ = safe_abort(agent, fence)
        conn

      {:tcp_error, raw_sock, _reason} when raw_sock == sock_monitor ->
        _ = safe_abort(agent, fence)
        conn

      {:ssl_error, raw_sock, _reason} when raw_sock == sock_monitor ->
        _ = safe_abort(agent, fence)
        conn

      {:DOWN, ^agent_mon, :process, ^agent_pid, reason} ->
        conn = drain_stream_output(conn, op_ref)
        frame = encode_terminal_frame({:error, {:agent_down, reason}})

        case chunk(conn, frame) do
          {:ok, next_conn} -> next_conn
          {:error, _reason} -> conn
        end

      {:EXIT, from, reason}
      when reason == :shutdown or (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
        _ = safe_abort(agent, fence)
        send(self(), {:EXIT, from, reason})
        conn
    end
  end

  defp drain_stream_output(conn, op_ref) do
    receive do
      {:remote_exec_output, ^op_ref, chunk} ->
        frame = encode_ndjson(%{"type" => "output", "data_b64" => Base.encode64(chunk)})

        case chunk(conn, frame) do
          {:ok, next_conn} -> drain_stream_output(next_conn, op_ref)
          {:error, _reason} -> conn
        end
    after
      0 -> conn
    end
  end

  defp arm_socket_disconnect(%Plug.Conn{adapter: {_mod, %{transport: %{socket: ti_sock}}}}) do
    raw = Map.get(ti_sock, :socket)
    _ = ThousandIsland.Socket.setopts(ti_sock, active: :once)
    {raw, ti_sock}
  rescue
    _ -> {nil, nil}
  catch
    _, _ -> {nil, nil}
  end

  defp arm_socket_disconnect(_conn), do: {nil, nil}

  defp safe_abort(agent, fence) do
    RemoteAgent.abort(agent, fence)
  catch
    :exit, _ -> :ok
  end

  defp encode_terminal_frame({:ok, res}) do
    encode_ndjson(%{
      "type" => "result",
      "result" => %{
        "exit_code" => res.exit_code,
        "output_b64" => Base.encode64(res.output),
        "truncated" => res.truncated,
        "skipped_bytes" => res.skipped_bytes,
        "full_output_path" => res.full_output_path
      }
    })
  end

  defp encode_terminal_frame({:error, %{reason: reason} = err}) do
    encode_ndjson(%{
      "type" => "error",
      "error" => %{
        "reason" => encode_reason(reason),
        "output_b64" => Base.encode64(Map.get(err, :output, "")),
        "truncated" => Map.get(err, :truncated, false),
        "skipped_bytes" => Map.get(err, :skipped_bytes, 0),
        "full_output_path" => Map.get(err, :full_output_path)
      }
    })
  end

  defp encode_terminal_frame({:error, reason}) do
    encode_ndjson(%{
      "type" => "error",
      "error" => %{"reason" => encode_reason(reason)}
    })
  end

  defp encode_ndjson(map) do
    [JSON.encode_to_iodata!(map), "\n"]
  end

  # --- Parameter validation & error mapping ---

  defp auth_plug(conn, _opts) do
    H.RemoteAgent.HTTP.AuthPlug.call(conn, remote_opts(conn))
  end

  defp remote_opts(conn), do: conn.assigns[:remote_opts] || []

  defp agent(conn) do
    case Keyword.fetch!(remote_opts(conn), :agent) do
      {:ets, table} ->
        case :ets.lookup(table, :agent) do
          [{:agent, pid}] when is_pid(pid) -> pid
          _ -> nil
        end

      other ->
        other
    end
  rescue
    ArgumentError -> nil
  end

  defp safe_descriptor(nil), do: {:error, {:agent_down, :noproc}}

  defp safe_descriptor(agent) do
    {:ok, RemoteAgent.descriptor(agent)}
  catch
    :exit, reason -> {:error, {:agent_down, reason}}
  end

  defp safe_active_fences(nil), do: {:error, {:agent_down, :noproc}}

  defp safe_active_fences(agent) do
    {:ok, RemoteAgent.active_fences(agent)}
  catch
    :exit, reason -> {:error, {:agent_down, reason}}
  end

  defp body(conn), do: if(is_map(conn.body_params), do: conn.body_params, else: %{})

  defp require_string(params, key) do
    case Map.get(params, key) do
      val when is_binary(val) -> {:ok, val}
      _ -> {:error, {:bad_request, "#{key} must be a string"}}
    end
  end

  defp require_int(params, key) do
    case Map.get(params, key) do
      val when is_integer(val) -> {:ok, val}
      _ -> {:error, {:bad_request, "#{key} must be an integer"}}
    end
  end

  defp optional_cwd_opts(params) do
    build_opts(params, [{"cwd", :cwd, :string}])
  end

  defp decode_write_content(params) do
    case Map.fetch(params, "content_b64") do
      {:ok, b64} when is_binary(b64) ->
        case Base.decode64(b64) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, {:bad_request, "invalid content_b64"}}
        end

      _ ->
        case Map.fetch(params, "content") do
          {:ok, text} when is_binary(text) -> {:ok, text}
          _ -> {:error, {:bad_request, "content_b64 or content string required"}}
        end
    end
  end

  defp build_opts(params, specs) do
    specs
    |> Enum.reduce_while({:ok, []}, fn {json_key, opt_key, type}, {:ok, acc} ->
      case Map.fetch(params, json_key) do
        :error ->
          {:cont, {:ok, acc}}

        {:ok, nil} ->
          {:cont, {:ok, acc}}

        {:ok, val} ->
          case validate_opt_value(type, val) do
            {:ok, checked} -> {:cont, {:ok, [{opt_key, checked} | acc]}}
            :error -> {:halt, {:error, {:bad_request, "invalid #{json_key}"}}}
          end
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp validate_opt_value(:string, val) when is_binary(val), do: {:ok, val}
  defp validate_opt_value(:integer, val) when is_integer(val), do: {:ok, val}
  defp validate_opt_value(:boolean, val) when is_boolean(val), do: {:ok, val}

  defp validate_opt_value(:string_list, val) when is_list(val) do
    if Enum.all?(val, &is_binary/1), do: {:ok, val}, else: :error
  end

  defp validate_opt_value(_type, _val), do: :error

  defp decode_command(%{"type" => "shell", "command" => cmd}) when is_binary(cmd),
    do: {:ok, {:shell, cmd}}

  defp decode_command(%{"type" => "argv", "argv" => [exe | _] = argv})
       when is_binary(exe) and is_list(argv) do
    if Enum.all?(argv, &is_binary/1),
      do: {:ok, {:argv, argv}},
      else: {:error, :invalid_command}
  end

  defp decode_command(_), do: {:error, :invalid_command}

  defp decode_exec_opts(params) do
    with {:ok, fence_opts} <- decode_optional_fence_opts(params["fence"]),
         {:ok, base_opts} <-
           build_opts(params, [
             {"cwd", :cwd, :string},
             {"lease_ms", :lease_ms, :integer},
             {"timeout_ms", :timeout_ms, :integer},
             {"window_bytes", :window_bytes, :integer},
             {"window_lines", :window_lines, :integer},
             {"raw_output", :raw_output, :boolean},
             {"spill_output", :spill_output, :boolean}
           ]),
         {:ok, env_opts} <- decode_env_opt(params["env"]) do
      {:ok, fence_opts ++ base_opts ++ env_opts}
    end
  end

  defp decode_optional_fence_opts(nil), do: {:ok, []}

  defp decode_optional_fence_opts(fence_map) do
    with {:ok, {sid, inc, tid, aid}} <- decode_fence(fence_map) do
      {:ok, [session_id: sid, incarnation: inc, task_id: tid, attempt_id: aid]}
    end
  end

  defp decode_fence(%{
         "session_id" => sid,
         "incarnation" => inc,
         "task_id" => tid,
         "attempt_id" => aid
       })
       when is_binary(sid) and sid != "" and is_integer(inc) and inc >= 0 and
              (is_integer(tid) or (is_binary(tid) and tid != "")) and
              (is_integer(aid) or (is_binary(aid) and aid != "")) do
    {:ok, {sid, inc, tid, aid}}
  end

  defp decode_fence(_), do: {:error, {:bad_request, "invalid fence"}}

  defp decode_env_opt(nil), do: {:ok, []}

  defp decode_env_opt(env) when is_map(env) do
    valid? =
      Enum.all?(env, fn
        {k, v} when is_binary(k) and (is_binary(v) or is_nil(v) or is_boolean(v)) -> true
        _ -> false
      end)

    if valid?, do: {:ok, [env: env]}, else: {:error, {:bad_request, "invalid env"}}
  end

  defp decode_env_opt(_), do: {:error, {:bad_request, "invalid env"}}

  defp encode_fence({sid, inc, tid, aid}) do
    %{
      "session_id" => sid,
      "incarnation" => inc,
      "task_id" => tid,
      "attempt_id" => aid
    }
  end

  defp send_agent_error(conn, :stale_fence),
    do: send_json(conn, 409, %{"error" => "stale_fence"})

  defp send_agent_error(conn, :not_found),
    do: send_json(conn, 404, %{"error" => "not_found"})

  defp send_agent_error(conn, :enoent),
    do: send_json(conn, 404, %{"error" => "enoent"})

  defp send_agent_error(conn, {:enoent, detail}),
    do: send_json(conn, 404, %{"error" => "enoent", "detail" => to_string(detail)})

  defp send_agent_error(conn, {:bad_request, msg}),
    do: send_json(conn, 422, %{"error" => "bad_request", "detail" => msg})

  defp send_agent_error(conn, reason) when is_atom(reason) do
    send_json(conn, 422, %{"error" => Atom.to_string(reason)})
  end

  defp send_agent_error(conn, {:agent_down, _reason}) do
    send_json(conn, 503, %{"error" => "agent_down"})
  end

  defp send_agent_error(conn, {:worker_crashed, _reason}) do
    send_json(conn, 500, %{"error" => "worker_crashed"})
  end

  defp send_agent_error(conn, reason) do
    send_json(conn, 422, %{"error" => encode_reason(reason)})
  end

  defp encode_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp encode_reason({:agent_down, _}), do: "agent_down"
  defp encode_reason({:worker_crashed, _}), do: "worker_crashed"
  defp encode_reason(_other), do: "internal_error"

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(payload))
  end
end
