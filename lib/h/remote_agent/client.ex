defmodule H.RemoteAgent.Client do
  @moduledoc """
  HTTP / Unix domain socket client handle for `H.RemoteAgent.HTTP`.

  Implements the client side of the `H.RemoteAgent` seam (`descriptor/1`, `cwd/1`,
  filesystem operations, fenced streaming `exec/3` with active lease heartbeats,
  `renew_lease/3`, `abort/2`, and `active_fences/1`).

  Bearer tokens are wrapped in `%H.Credentials.Redacted{}` so credentials are
  never exposed through `Inspect`.
  """

  alias H.Credentials.Redacted
  alias H.ExecutionEnv
  alias H.RemoteAgent.Client.ExecStream
  alias H.RemoteAgent.Wire

  @default_request_timeout_ms 30_000
  @default_lease_ms 30_000
  @default_heartbeat_ms 5_000
  @default_abort_timeout_ms 10_000

  @enforce_keys [:token]
  defstruct [
    :base_url,
    :unix_socket,
    :token,
    :host,
    :headers,
    request_timeout_ms: @default_request_timeout_ms,
    lease_ms: @default_lease_ms,
    heartbeat_ms: @default_heartbeat_ms
  ]

  @type t :: %__MODULE__{
          base_url: nil | String.t(),
          unix_socket: nil | String.t(),
          token: Redacted.t(),
          host: nil | String.t(),
          headers: nil | [{String.t(), String.t()}],
          request_timeout_ms: pos_integer(),
          lease_ms: pos_integer(),
          heartbeat_ms: pos_integer()
        }

  @doc """
  Constructs a `%H.RemoteAgent.Client{}` from `url_or_opts` and optional `opts`.
  """
  @spec new(String.t() | keyword(), keyword()) :: t()
  def new(url_or_opts, opts \\ [])

  def new(url, opts) when is_binary(url) and is_list(opts) do
    opts |> Keyword.put(:base_url, url) |> new()
  end

  def new(opts, extra_opts) when is_list(opts) and is_list(extra_opts) do
    merged = Keyword.merge(opts, extra_opts)

    token =
      case Keyword.get(merged, :token) do
        %Redacted{} = redacted ->
          redacted

        raw when is_binary(raw) and byte_size(raw) > 0 ->
          trimmed = String.trim(raw)

          if trimmed == "" do
            raise ArgumentError, "expected non-empty :token"
          else
            %Redacted{value: trimmed}
          end

        other ->
          raise ArgumentError, "expected non-empty :token, got: #{inspect(other)}"
      end

    unix_socket = Keyword.get(merged, :unix_socket)
    raw_url = Keyword.get(merged, :base_url) || Keyword.get(merged, :url)

    {base_url, unix_socket} =
      cond do
        is_binary(unix_socket) and unix_socket != "" ->
          {String.trim_trailing(raw_url || "http://localhost", "/"), unix_socket}

        is_binary(raw_url) and raw_url != "" ->
          {String.trim_trailing(raw_url, "/"), nil}

        true ->
          raise ArgumentError, "expected either :base_url/:url or :unix_socket"
      end

    request_timeout_ms =
      validate_pos_int!(
        Keyword.get(merged, :request_timeout_ms, @default_request_timeout_ms),
        :request_timeout_ms
      )

    lease_ms =
      validate_pos_int!(Keyword.get(merged, :lease_ms, @default_lease_ms), :lease_ms)

    heartbeat_ms =
      validate_pos_int!(
        Keyword.get(merged, :heartbeat_ms, @default_heartbeat_ms),
        :heartbeat_ms
      )

    headers =
      merged
      |> Keyword.get(:headers, [])
      |> Enum.map(fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)

    host = Keyword.get(merged, :host)

    %__MODULE__{
      base_url: base_url,
      unix_socket: unix_socket,
      token: token,
      host: host,
      headers: headers,
      request_timeout_ms: request_timeout_ms,
      lease_ms: lease_ms,
      heartbeat_ms: heartbeat_ms
    }
  end

  @doc "Fetches the remote agent descriptor (`%{id, kind, cwd}`)."
  @spec descriptor(t()) :: %{id: String.t(), kind: String.t(), cwd: String.t()}
  def descriptor(%__MODULE__{} = client) do
    case fetch_descriptor(client) do
      {:ok, desc} -> desc
      {:error, reason} -> exit(reason)
    end
  end

  @doc false
  @spec fetch_descriptor(t()) ::
          {:ok, %{id: String.t(), kind: String.t(), cwd: String.t()}} | {:error, term()}
  def fetch_descriptor(%__MODULE__{} = client) do
    case get_json(client, "/v1/descriptor") do
      {:ok, %{"id" => id, "kind" => kind, "cwd" => cwd}} ->
        {:ok, %{id: id, kind: kind, cwd: cwd}}

      {:ok, other} ->
        {:error, {:invalid_descriptor, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Fetches the remote agent base working directory."
  @spec cwd(t()) :: String.t()
  def cwd(%__MODULE__{} = client), do: descriptor(client).cwd

  @doc "Remotely resolves `path` and verifies that it exists as a directory."
  @spec bind_cwd(t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def bind_cwd(%__MODULE__{} = client, path, opts \\ []) when is_binary(path) and is_list(opts) do
    payload = put_optional_cwd(%{"path" => path}, opts)

    case post_json(client, "/v1/fs/bind_cwd", payload) do
      {:ok, %{"cwd" => resolved}} when is_binary(resolved) -> {:ok, resolved}
      {:ok, _} -> {:error, :invalid_response}
      {:error, _} = err -> err
    end
  end

  @doc "Remotely resolves `path` using target POSIX path semantics."
  @spec resolve_path(t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def resolve_path(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload = put_optional_cwd(%{"path" => path}, opts)

    case post_json(client, "/v1/fs/resolve_path", payload) do
      {:ok, %{"path" => resolved}} when is_binary(resolved) -> {:ok, resolved}
      {:ok, _} -> {:error, :invalid_response}
      {:error, _} = err -> err
    end
  end

  @doc "Remotely canonicalizes `path` by resolving symlinks on the target agent."
  @spec canonical_path(t(), String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def canonical_path(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload = put_optional_cwd(%{"path" => path}, opts)

    case post_json(client, "/v1/fs/canonical_path", payload) do
      {:ok, %{"path" => resolved}} when is_binary(resolved) -> {:ok, resolved}
      {:ok, _} -> {:error, :invalid_response}
      {:error, _} = err -> err
    end
  end

  @doc "Reads bounded UTF-8 lines from a remote file."
  @spec read_file_lines(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_file_lines(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload =
      %{"path" => path}
      |> put_optional_cwd(opts)
      |> maybe_put_opt("offset", Keyword.get(opts, :offset))
      |> maybe_put_opt("limit", Keyword.get(opts, :limit))
      |> maybe_put_opt("max_bytes", Keyword.get(opts, :max_bytes))
      |> maybe_put_opt("no_follow", Keyword.get(opts, :no_follow))

    case post_json(client, "/v1/fs/read_lines", payload) do
      {:ok, %{"lines" => lines} = data} when is_list(lines) ->
        {:ok,
         %{
           lines: lines,
           start_line: Map.get(data, "start_line"),
           total_lines_read: Map.get(data, "total_lines_read"),
           has_more: Map.get(data, "has_more", false),
           truncated_by_bytes: Map.get(data, "truncated_by_bytes", false)
         }}

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, _} = err ->
        err
    end
  end

  @doc "Reads bounded raw bytes from a remote file."
  @spec read_file_bytes(t(), String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def read_file_bytes(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload =
      %{"path" => path}
      |> put_optional_cwd(opts)
      |> maybe_put_opt("max_bytes", Keyword.get(opts, :max_bytes))
      |> maybe_put_opt("no_follow", Keyword.get(opts, :no_follow))

    case post_json(client, "/v1/fs/read_bytes", payload) do
      {:ok, %{"content_b64" => b64}} when is_binary(b64) ->
        case Base.decode64(b64) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :invalid_base64}
        end

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, _} = err ->
        err
    end
  end

  @doc "Reads one bounded byte range from a remote file."
  @spec read_file_range(t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def read_file_range(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload =
      %{"path" => path}
      |> put_optional_cwd(opts)
      |> maybe_put_opt("offset", Keyword.get(opts, :offset))
      |> maybe_put_opt("max_bytes", Keyword.get(opts, :max_bytes))
      |> maybe_put_opt("no_follow", Keyword.get(opts, :no_follow))

    case post_json(client, "/v1/fs/read_range", payload) do
      {:ok, %{"content_b64" => b64, "offset" => offset, "eof" => eof?}}
      when is_binary(b64) and is_integer(offset) and offset >= 0 and is_boolean(eof?) ->
        case Base.decode64(b64) do
          {:ok, bytes} -> {:ok, %{bytes: bytes, offset: offset, eof?: eof?}}
          :error -> {:error, :invalid_base64}
        end

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, _} = err ->
        err
    end
  end

  @doc "Atomically writes `content` to a remote file, creating missing parent directories."
  @spec write_file(t(), String.t(), iodata(), keyword()) :: :ok | {:error, term()}
  def write_file(%__MODULE__{} = client, path, content, opts \\ [])
      when is_binary(path) and is_list(opts) do
    bin = IO.iodata_to_binary(content)

    payload =
      %{"path" => path, "content_b64" => Base.encode64(bin)}
      |> put_optional_cwd(opts)

    case post_json(client, "/v1/fs/write_file", payload) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc "Lists a remote directory with sorting, pagination, hidden/dir filters, and markers."
  @spec list_dir(t(), String.t(), keyword()) ::
          {:ok, %{entries: [map()], next_cursor: nil | non_neg_integer()}} | {:error, term()}
  def list_dir(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload =
      %{"path" => path}
      |> put_optional_cwd(opts)
      |> maybe_put_opt("limit", Keyword.get(opts, :limit))
      |> maybe_put_opt("cursor", Keyword.get(opts, :cursor))
      |> maybe_put_opt("include_hidden", Keyword.get(opts, :include_hidden))
      |> maybe_put_opt("only_dirs", Keyword.get(opts, :only_dirs))
      |> maybe_put_opt("markers", Keyword.get(opts, :markers))

    case post_json(client, "/v1/fs/list_dir", payload) do
      {:ok, %{"entries" => entries} = data} when is_list(entries) ->
        if Enum.all?(entries, &is_map/1) do
          {:ok,
           %{
             entries: Enum.map(entries, &Wire.decode_list_dir_entry/1),
             next_cursor: Map.get(data, "next_cursor")
           }}
        else
          {:error, :invalid_response}
        end

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, _} = err ->
        err
    end
  end

  @doc "Recursively discovers bounded files and directories on the remote agent."
  @spec list_files(t(), String.t(), keyword()) ::
          {:ok, %{entries: [map()], truncated: boolean()}} | {:error, term()}
  def list_files(%__MODULE__{} = client, path, opts \\ [])
      when is_binary(path) and is_list(opts) do
    payload =
      %{"path" => path}
      |> put_optional_cwd(opts)
      |> maybe_put_opt("limit", Keyword.get(opts, :limit))
      |> maybe_put_opt("max_bytes", Keyword.get(opts, :max_bytes))
      |> maybe_put_opt("max_depth", Keyword.get(opts, :max_depth))
      |> maybe_put_opt("max_scanned", Keyword.get(opts, :max_scanned))
      |> maybe_put_opt("timeout_ms", Keyword.get(opts, :timeout_ms))
      |> maybe_put_opt("include_hidden", Keyword.get(opts, :include_hidden))
      |> maybe_put_opt("include_dirs", Keyword.get(opts, :include_dirs))
      |> maybe_put_opt("exclude", Keyword.get(opts, :exclude))
      |> maybe_put_opt("query", Keyword.get(opts, :query))
      |> maybe_put_opt("no_follow", Keyword.get(opts, :no_follow))

    case post_json(client, "/v1/fs/list_files", payload) do
      {:ok, %{"entries" => entries} = data} when is_list(entries) ->
        if Enum.all?(entries, &is_map/1) do
          {:ok,
           %{
             entries: Enum.map(entries, &Wire.decode_list_files_entry/1),
             truncated: Map.get(data, "truncated", false) == true
           }}
        else
          {:error, :invalid_response}
        end

      {:ok, _} ->
        {:error, :invalid_response}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Executes `command` on the remote HTTP agent with fencing, lease heartbeats,
  live output streaming, and `abort_ref` support.
  """
  @spec exec(t(), ExecutionEnv.command(), keyword()) ::
          {:ok, ExecutionEnv.exec_result()} | {:error, term()}
  def exec(%__MODULE__{} = client, command, opts \\ []) when is_list(opts) do
    with {:ok, cmd_payload} <- Wire.encode_command(command),
         {:ok, fence} <- Wire.resolve_fence(opts),
         {:ok, lease_ms} <- validate_lease_ms(Keyword.get(opts, :lease_ms, client.lease_ms)) do
      heartbeat_ms =
        case Keyword.get(opts, :heartbeat_ms, client.heartbeat_ms) do
          ms when is_integer(ms) and ms > 0 -> ms
          _ -> client.heartbeat_ms
        end

      payload =
        %{
          "command" => cmd_payload,
          "fence" => Wire.encode_fence(fence),
          "lease_ms" => lease_ms
        }
        |> put_optional_cwd(opts)
        |> maybe_put_opt("timeout_ms", Keyword.get(opts, :timeout_ms))
        |> maybe_put_opt("window_bytes", Keyword.get(opts, :window_bytes))
        |> maybe_put_opt("window_lines", Keyword.get(opts, :window_lines))
        |> maybe_put_opt("raw_output", Keyword.get(opts, :raw_output))
        |> maybe_put_opt("spill_output", Keyword.get(opts, :spill_output))
        |> maybe_put_env(Keyword.get(opts, :env))

      stream_req =
        req_opts(client, "/v1/exec/stream",
          json: payload,
          into: :self,
          receive_timeout: :infinity
        )

      ExecStream.run(stream_req, %{
        client: client,
        fence: fence,
        lease_ms: lease_ms,
        heartbeat_ms: heartbeat_ms,
        abort_ref: Keyword.get(opts, :abort_ref),
        on_output: Keyword.get(opts, :on_output)
      })
    end
  end

  @doc "Renews the lease TTL (in milliseconds) for an active fenced execution."
  @spec renew_lease(t(), tuple(), pos_integer()) ::
          :ok | {:error, :not_found | :invalid_lease_ms | {:agent_down, term()} | term()}
  def renew_lease(%__MODULE__{} = client, {_s, _i, _t, _a} = fence, lease_ms) do
    if is_integer(lease_ms) and lease_ms > 0 do
      payload = %{"fence" => Wire.encode_fence(fence), "lease_ms" => lease_ms}

      case post_json(client, "/v1/exec/renew", payload) do
        {:ok, _} -> :ok
        {:error, _} = err -> err
      end
    else
      {:error, :invalid_lease_ms}
    end
  end

  @doc "Aborts an active fenced execution and waits for its process group to be reaped."
  @spec abort(t(), tuple()) :: :ok | {:error, :not_found | {:agent_down, term()} | term()}
  def abort(%__MODULE__{} = client, {_s, _i, _t, _a} = fence) do
    payload = %{"fence" => Wire.encode_fence(fence)}

    case post_json(client, "/v1/exec/abort", payload, @default_abort_timeout_ms) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc "Returns the list of currently active execution fences on the remote agent."
  @spec active_fences(t()) :: [tuple()]
  def active_fences(%__MODULE__{} = client) do
    case get_json(client, "/v1/exec/fences") do
      {:ok, %{"fences" => fences}} when is_list(fences) ->
        if Enum.all?(fences, &Wire.valid_wire_fence?/1) do
          Enum.map(fences, &Wire.decode_wire_fence/1)
        else
          exit({:invalid_fences_response, fences})
        end

      {:ok, other} ->
        exit({:invalid_fences_response, other})

      {:error, reason} ->
        exit(reason)
    end
  end

  defp get_json(client, path) do
    case Req.get(req_opts(client, path, receive_timeout: client.request_timeout_ms)) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        Wire.decode_http_error(status, body)

      {:error, reason} ->
        {:error, {:agent_down, reason}}
    end
  end

  defp post_json(client, path, payload, timeout_ms \\ nil) do
    timeout = timeout_ms || client.request_timeout_ms

    case Req.post(req_opts(client, path, json: payload, receive_timeout: timeout)) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        Wire.decode_http_error(status, body)

      {:error, reason} ->
        {:error, {:agent_down, reason}}
    end
  end

  defp req_opts(%__MODULE__{} = client, path, extra) do
    %Redacted{value: raw_token} = client.token

    base_headers =
      [{"authorization", "Bearer #{raw_token}"}] ++
        if(is_binary(client.host) and client.host != "", do: [{"host", client.host}], else: []) ++
        (client.headers || [])

    opts =
      [
        url: client.base_url <> path,
        headers: base_headers,
        retry: false
      ] ++ extra

    if client.unix_socket do
      Keyword.put(opts, :unix_socket, client.unix_socket)
    else
      opts
    end
  end

  defp put_optional_cwd(payload, opts) do
    case Keyword.get(opts, :cwd) do
      cwd when is_binary(cwd) -> Map.put(payload, "cwd", cwd)
      _ -> payload
    end
  end

  defp maybe_put_opt(payload, _key, nil), do: payload
  defp maybe_put_opt(payload, key, val), do: Map.put(payload, key, val)

  defp maybe_put_env(payload, nil), do: payload

  defp maybe_put_env(payload, env) when is_map(env) or is_list(env) do
    encoded =
      Map.new(env, fn
        {k, nil} -> {to_string(k), nil}
        {k, false} -> {to_string(k), false}
        {k, v} -> {to_string(k), to_string(v)}
      end)

    Map.put(payload, "env", encoded)
  end

  defp validate_lease_ms(nil), do: {:ok, nil}
  defp validate_lease_ms(ms) when is_integer(ms) and ms > 0, do: {:ok, ms}
  defp validate_lease_ms(_), do: {:error, :invalid_lease_ms}

  defp validate_pos_int!(val, _key) when is_integer(val) and val > 0, do: val

  defp validate_pos_int!(val, key) do
    raise ArgumentError, "expected positive integer #{inspect(key)}, got: #{inspect(val)}"
  end
end
