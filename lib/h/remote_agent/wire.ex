defmodule H.RemoteAgent.Wire do
  @moduledoc false

  @known_reasons %{
    "stale_fence" => :stale_fence,
    "invalid_lease_ms" => :invalid_lease_ms,
    "not_found" => :not_found,
    "aborted" => :aborted,
    "timeout" => :timeout,
    "lease_expired" => :lease_expired,
    "client_down" => :client_down,
    "invalid_command" => :invalid_command,
    "einval" => :einval,
    "enoent" => :enoent,
    "enotdir" => :enotdir,
    "eisdir" => :eisdir,
    "eacces" => :eacces,
    "eperm" => :eperm,
    "eio" => :eio,
    "enospc" => :enospc,
    "erofs" => :erofs,
    "emfile" => :emfile,
    "eexist" => :eexist,
    "eloop" => :eloop,
    "symlink_not_followed" => :symlink_not_followed,
    "not_regular_file" => :not_regular_file,
    "binary_file" => :binary_file,
    "file_too_large" => :file_too_large,
    "invalid_offset" => :invalid_offset,
    "invalid_limit" => :invalid_limit,
    "invalid_max_bytes" => :invalid_max_bytes,
    "invalid_cursor" => :invalid_cursor,
    "invalid_include_hidden" => :invalid_include_hidden,
    "invalid_only_dirs" => :invalid_only_dirs,
    "invalid_markers" => :invalid_markers,
    "invalid_max_depth" => :invalid_max_depth,
    "invalid_max_scanned" => :invalid_max_scanned,
    "invalid_timeout_ms" => :invalid_timeout_ms,
    "invalid_include_dirs" => :invalid_include_dirs,
    "invalid_exclude" => :invalid_exclude,
    "invalid_query" => :invalid_query,
    "invalid_no_follow" => :invalid_no_follow,
    "partial_unsupported" => :partial_unsupported,
    "file_changed" => :file_changed,
    "unauthorized" => :unauthorized,
    "bad_request" => :bad_request
  }

  def resolve_fence(opts) do
    session_id = Keyword.get(opts, :session_id)
    incarnation = Keyword.get(opts, :incarnation)
    task_id = Keyword.get(opts, :task_id)
    attempt_id = Keyword.get(opts, :attempt_id)

    cond do
      not is_nil(session_id) and not is_nil(incarnation) and not is_nil(task_id) and
          not is_nil(attempt_id) ->
        {:ok, {session_id, incarnation, task_id, attempt_id}}

      is_nil(session_id) and is_nil(incarnation) and is_nil(task_id) and is_nil(attempt_id) ->
        {:ok,
         {"client-#{System.pid()}", 0, "auto",
          "auto-#{System.unique_integer([:positive, :monotonic])}-#{System.system_time(:microsecond)}"}}

      true ->
        {:ok,
         {session_id || "anon", incarnation || 0, task_id || 0,
          attempt_id ||
            "auto-#{System.unique_integer([:positive, :monotonic])}-#{System.system_time(:microsecond)}"}}
    end
  end

  def encode_fence({session_id, incarnation, task_id, attempt_id}) do
    %{
      "session_id" => session_id,
      "incarnation" => incarnation,
      "task_id" => task_id,
      "attempt_id" => attempt_id
    }
  end

  def valid_wire_fence?(%{
        "session_id" => _,
        "incarnation" => _,
        "task_id" => _,
        "attempt_id" => _
      }),
      do: true

  def valid_wire_fence?(_), do: false

  def decode_wire_fence(%{
        "session_id" => session_id,
        "incarnation" => incarnation,
        "task_id" => task_id,
        "attempt_id" => attempt_id
      }) do
    {session_id, incarnation, task_id, attempt_id}
  end

  def validate_fence(%{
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

  def validate_fence(_), do: {:error, {:bad_request, "invalid fence"}}

  def encode_command({:shell, cmd}) when is_binary(cmd),
    do: {:ok, %{"type" => "shell", "command" => cmd}}

  def encode_command({:argv, [exe | _] = argv}) when is_binary(exe) and is_list(argv) do
    if Enum.all?(argv, &is_binary/1) do
      {:ok, %{"type" => "argv", "argv" => argv}}
    else
      {:error, :invalid_command}
    end
  end

  def encode_command(_), do: {:error, :invalid_command}

  def decode_command(%{"type" => "shell", "command" => cmd}) when is_binary(cmd),
    do: {:ok, {:shell, cmd}}

  def decode_command(%{"type" => "argv", "argv" => [exe | _] = argv})
      when is_binary(exe) and is_list(argv) do
    if Enum.all?(argv, &is_binary/1),
      do: {:ok, {:argv, argv}},
      else: {:error, :invalid_command}
  end

  def decode_command(_), do: {:error, :invalid_command}

  def encode_output_frame(chunk) do
    encode_ndjson(%{"type" => "output", "data_b64" => Base.encode64(chunk)})
  end

  def encode_terminal_frame({:ok, res}) do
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

  def encode_terminal_frame({:error, %{reason: reason} = err}) do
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

  def encode_terminal_frame({:error, reason}) do
    encode_ndjson(%{
      "type" => "error",
      "error" => %{"reason" => encode_reason(reason)}
    })
  end

  def encode_ndjson(map), do: [JSON.encode_to_iodata!(map), "\n"]

  def encode_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  def encode_reason({:agent_down, _}), do: "agent_down"
  def encode_reason({:worker_crashed, _}), do: "worker_crashed"
  def encode_reason(_other), do: "internal_error"

  def decode_reason("agent_down"), do: {:agent_down, :remote_agent_down}
  def decode_reason("worker_crashed"), do: {:worker_crashed, :remote_worker_crashed}

  def decode_reason(reason) when is_binary(reason) do
    Map.get(@known_reasons, reason, reason)
  end

  def decode_reason(other), do: other

  def decode_exec_result(map) when is_map(map) do
    with {:ok, output} <- decode_optional_output(map) do
      {:ok,
       %{
         exit_code: map["exit_code"],
         output: output,
         truncated: map["truncated"] == true,
         skipped_bytes: map["skipped_bytes"] || 0,
         full_output_path: map["full_output_path"]
       }}
    end
  end

  def decode_exec_error(%{"reason" => reason} = err) when is_map(err) do
    if Map.has_key?(err, "output_b64") or Map.has_key?(err, "output") do
      case decode_optional_output(err) do
        {:ok, output} ->
          {:error,
           %{
             reason: decode_reason(reason),
             output: output,
             truncated: err["truncated"] == true,
             skipped_bytes: err["skipped_bytes"] || 0,
             full_output_path: err["full_output_path"]
           }}

        {:error, _} = decode_err ->
          decode_err
      end
    else
      {:error, decode_reason(reason)}
    end
  end

  def decode_exec_error(other), do: {:error, decode_reason(other)}

  def decode_http_error(status, body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decode_http_error(status, decoded)
      {:error, _} -> {:error, {:http_error, status, body}}
    end
  end

  def decode_http_error(401, %{"error" => "unauthorized"}), do: {:error, :unauthorized}

  def decode_http_error(503, %{"error" => "agent_down"}),
    do: {:error, {:agent_down, :remote_agent_down}}

  def decode_http_error(_status, %{"error" => reason} = body) when is_binary(reason) do
    case Map.get(body, "detail") do
      detail when is_binary(detail) and reason == "enoent" ->
        {:error, {:enoent, detail}}

      detail when is_binary(detail) ->
        {:error, {decode_reason(reason), detail}}

      _ ->
        {:error, decode_reason(reason)}
    end
  end

  def decode_http_error(status, body), do: {:error, {:http_error, status, body}}

  def decode_list_dir_entry(entry) when is_map(entry) do
    base = %{
      name: entry["name"],
      path: entry["path"],
      type: entry["type"],
      size: entry["size"]
    }

    base =
      case Map.fetch(entry, "target_type") do
        {:ok, tt} when is_binary(tt) -> Map.put(base, :target_type, tt)
        _ -> base
      end

    case Map.fetch(entry, "markers") do
      {:ok, markers} when is_list(markers) -> Map.put(base, :markers, markers)
      _ -> base
    end
  end

  def decode_list_files_entry(entry) when is_map(entry) do
    %{
      path: entry["path"],
      type: entry["type"],
      size: entry["size"]
    }
  end

  defp decode_optional_output(%{"output_b64" => b64}) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, :invalid_base64}
    end
  end

  defp decode_optional_output(%{"output_b64" => _}), do: {:error, :invalid_base64}
  defp decode_optional_output(%{"output" => out}) when is_binary(out), do: {:ok, out}
  defp decode_optional_output(_), do: {:ok, ""}
end
