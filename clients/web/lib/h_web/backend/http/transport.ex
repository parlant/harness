defmodule HWeb.Backend.HTTP.Transport do
  @moduledoc """
  Low-level `Req` HTTP/UDS request plumbing, error-code decoding, cookie
  extraction, and NDJSON workspace chunk streaming for `HWeb.Backend.HTTP`.
  """

  alias H.Credentials.Redacted
  alias HWeb.Backend.HTTP.{Config, Wire}

  @max_ndjson_line_bytes 2_097_152

  @error_codes %{
    "not_found" => :not_found,
    "unknown_environment" => :unknown_environment,
    "workspace_unavailable" => :workspace_unavailable,
    "harness_unavailable" => :harness_unavailable,
    "daemon_draining" => :daemon_draining,
    "catalog_unavailable" => :catalog_unavailable,
    "session_unavailable" => :session_unavailable,
    "invalid_api_key_profile" => :invalid_api_key_profile,
    "too_many_account_sources" => :too_many_account_sources,
    "unknown_account_source" => :unknown_account_source,
    "invalid_login_request" => :invalid_login_request,
    "credential_unavailable" => :credential_unavailable,
    "credential_store_unavailable" => :credential_store_unavailable,
    "login_unavailable" => :login_unavailable,
    "login_not_found" => :login_not_found,
    "login_busy" => :login_busy,
    "login_request_conflict" => :login_request_conflict,
    "login_rate_limited" => :login_rate_limited,
    "accounts_unavailable" => :accounts_unavailable,
    "account_config_unavailable" => :account_config_unavailable,
    "accounts_busy" => :accounts_busy,
    "invalid_provider_config" => :invalid_provider_config,
    "unknown_provider_config" => :unknown_provider_config,
    "invalid_openai_compatible_json" => :invalid_openai_compatible_json,
    "stale_provider_config" => :stale_provider_config,
    "provider_key_binding" => :provider_key_binding,
    "provider_config_unavailable" => :provider_config_unavailable,
    "enoent" => :enoent,
    "eacces" => :eacces,
    "eperm" => :eperm,
    "not_directory" => :not_directory,
    "timeout" => :timeout,
    "busy" => :busy,
    "not_in_head" => :not_in_head,
    "not_in_commit" => :not_in_commit,
    "invalid_commit" => :invalid_commit,
    "commit_unavailable" => :commit_unavailable,
    "git_unavailable" => :git_unavailable,
    "tree_too_large" => :tree_too_large,
    "file_too_large" => :file_too_large,
    "unsupported_binary" => :unsupported_binary,
    "partial_unsupported" => :partial_unsupported,
    "invalid_offset" => :invalid_offset,
    "not_text" => :not_text,
    "file_changed" => :file_changed,
    "workspace_busy" => :workspace_busy,
    "read_only" => :read_only,
    "symlink_not_followed" => :symlink_not_followed,
    "invalid_path" => :invalid_path,
    "invalid_edit" => :invalid_edit,
    "review_unavailable" => :review_unavailable
  }

  @doc "Builds `Req` options for `path` using resolved `%Config{}` and optional `extra` overrides."
  @spec build_req_opts(Config.t(), String.t(), keyword()) :: keyword()
  def build_req_opts(%Config{} = cfg, path, extra \\ []) when is_binary(path) do
    %Redacted{value: raw_token} = cfg.token
    bearer? = Keyword.get(extra, :bearer?, true)
    extra_headers = Keyword.get(extra, :headers, [])

    headers =
      extra_headers
      |> maybe_prepend_header("host", cfg.host, is_binary(cfg.host) and cfg.host != "")
      |> maybe_prepend_header("authorization", "Bearer #{raw_token}", bearer? and raw_token != "")

    base =
      [
        url: cfg.base_url <> path,
        headers: headers,
        retry: false,
        receive_timeout: cfg.timeout_ms
      ]
      |> maybe_put_finch(extra, cfg.req_opts)
      |> Kernel.++(Keyword.drop(extra, [:bearer?, :headers]))
      |> Kernel.++(cfg.req_opts || [])
      |> normalize_finch_option()

    if cfg.unix_socket do
      Keyword.put(base, :unix_socket, cfg.unix_socket)
    else
      base
    end
  end

  @doc "Performs an authenticated `:get` or `:post` request and normalizes HTTP errors."
  @spec request(:get | :post, String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def request(method, path, opts \\ []) when method in [:get, :post] and is_binary(path) do
    with {:ok, cfg} <- Config.config(opts) do
      req_opts =
        build_req_opts(
          cfg,
          path,
          Keyword.take(opts, [:params, :json, :headers, :receive_timeout])
        )

      http_result =
        case method do
          :get -> Req.get(req_opts)
          :post -> Req.post(req_opts)
        end

      case http_result do
        {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
          {:ok, body}

        {:ok, %Req.Response{status: status, body: body}} ->
          {:error, decode_error(status, body)}

        {:error, reason} ->
          {:error, {:daemon_unavailable, reason}}
      end
    end
  end

  @doc "Performs an authenticated `GET` request with `query` parameters."
  @spec get_query(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def get_query(path, query, opts \\ []) when is_binary(path) and is_map(query) do
    request(:get, path, Keyword.put(opts, :params, query))
  end

  @doc "Performs an authenticated `POST` request with a JSON payload."
  @spec post_json(String.t(), map(), keyword()) :: {:ok, term()} | {:error, term()}
  def post_json(path, payload, opts \\ []) when is_binary(path) and is_map(payload) do
    request(:post, path, Keyword.put(opts, :json, payload))
  end

  @doc "Exchanges an auth credential or sign-in code for the `h_owner` session cookie."
  @spec post_browser_auth(Config.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def post_browser_auth(%Config{} = cfg, path, payload)
      when is_binary(path) and is_map(payload) do
    req_opts = build_req_opts(cfg, path, json: payload, bearer?: false)

    case Req.post(req_opts) do
      {:ok, %Req.Response{status: 200} = resp} ->
        case extract_owner_cookie(resp) do
          {:ok, cookie} -> {:ok, cookie}
          :error -> {:error, :auth_unavailable}
        end

      {:ok, %Req.Response{status: 401}} ->
        {:error, :unauthorized}

      {:ok, %Req.Response{}} ->
        {:error, :auth_unavailable}

      {:error, _} ->
        {:error, :auth_unavailable}
    end
  end

  @doc """
  Streams NDJSON frames from `/api/v1/fs/stream` through `emit`.

  Returns `:fallback_browse` on `404` so a split web client upgraded ahead of
  its daemon can fall back to `/api/v1/fs`.
  """
  @spec stream_workspace(Config.t(), map(), (map() -> :ok | :halt)) ::
          :ok | :halt | :fallback_browse | {:error, term()}
  def stream_workspace(%Config{} = cfg, query, emit)
      when is_map(query) and is_function(emit, 1) do
    into = fn {:data, data}, {req, resp} ->
      if resp.status == 200 do
        case workspace_chunk(resp.body <> data, emit) do
          {:more, rest} -> {:cont, {req, %{resp | body: rest}}}
          {:stop, result} -> {:halt, {req, %{resp | body: result}}}
        end
      else
        {:halt, {req, resp}}
      end
    end

    req_opts =
      build_req_opts(cfg, "/api/v1/fs/stream",
        params: query,
        into: into,
        headers: [{"accept-encoding", "identity"}],
        redirect: false
      )

    case Req.get(req_opts) do
      {:ok, %{status: 200, body: {:finished, result}}} ->
        result

      {:ok, %{status: 200}} ->
        {:error, :workspace_unavailable}

      {:ok, %{status: 404}} ->
        :fallback_browse

      {:ok, %{status: status}} ->
        {:error, decode_error(status, %{})}

      {:error, _reason} ->
        {:error, :workspace_unavailable}
    end
  end

  @doc "Maps an HTTP error status and decoded JSON body into a domain error reason."
  @spec decode_error(non_neg_integer(), term()) :: term()
  def decode_error(status, %{"code" => code} = body) when is_binary(code) do
    case Map.fetch(@error_codes, code) do
      {:ok, atom} -> atom
      :error -> decode_error(status, Map.delete(body, "code"))
    end
  end

  def decode_error(404, %{"error" => msg}) do
    Map.get(@error_codes, msg, :not_found)
  end

  def decode_error(404, _), do: :not_found

  def decode_error(409, %{"error" => msg}) when is_binary(msg) do
    Map.get(@error_codes, msg, {:conflict, msg})
  end

  def decode_error(422, %{"error" => msg}) when is_binary(msg) do
    Map.get(@error_codes, msg, {:bad_request, msg})
  end

  def decode_error(403, %{"error" => msg}) when is_binary(msg) do
    Map.get(@error_codes, msg, {:forbidden, msg})
  end

  def decode_error(429, %{"error" => msg}) when is_binary(msg) do
    Map.get(@error_codes, msg, {:rate_limited, msg})
  end

  def decode_error(503, %{"error" => "session quarantined", "reason" => reason}) do
    {:quarantined, reason}
  end

  def decode_error(503, %{"error" => msg}) when is_binary(msg) do
    Map.get(@error_codes, msg, :daemon_unavailable)
  end

  def decode_error(status, body), do: {:http_error, status, body}

  @doc "Extracts the `h_owner` session cookie from a `Req.Response`'s `set-cookie` headers."
  @spec extract_owner_cookie(Req.Response.t()) :: {:ok, String.t()} | :error
  def extract_owner_cookie(%Req.Response{} = resp) do
    resp.headers
    |> Enum.flat_map(fn
      {k, vals} when is_binary(k) ->
        if String.downcase(k) == "set-cookie", do: List.wrap(vals), else: []

      _ ->
        []
    end)
    |> Enum.find_value(:error, fn header ->
      case Regex.run(~r/\Ah_owner=([^;]+)/, header) do
        [_, cookie] when byte_size(cookie) > 0 -> {:ok, cookie}
        _ -> nil
      end
    end)
  end

  defp maybe_put_finch(base, extra, cfg_opts) do
    cfg_list = cfg_opts || []

    if Keyword.has_key?(extra, :finch) or Keyword.has_key?(cfg_list, :finch) or
         Keyword.has_key?(extra, :connect_options) or Keyword.has_key?(cfg_list, :connect_options) do
      base
    else
      case ensure_finch_pool() do
        nil -> base
        finch_name -> Keyword.put(base, :finch, name: finch_name)
      end
    end
  end

  defp normalize_finch_option(opts) do
    case Keyword.fetch(opts, :finch) do
      {:ok, name} when is_atom(name) and not is_nil(name) and not is_boolean(name) ->
        Keyword.put(opts, :finch, name: name)

      _ ->
        opts
    end
  end

  defp ensure_finch_pool do
    cond do
      not is_nil(Process.whereis(HWeb.Backend.Finch)) ->
        HWeb.Backend.Finch

      not is_nil(Process.whereis(HWeb.Supervisor)) ->
        spec = {Finch, name: HWeb.Backend.Finch, pools: %{default: [size: 32, count: 2]}}

        case Supervisor.start_child(HWeb.Supervisor, spec) do
          {:ok, _} -> HWeb.Backend.Finch
          {:error, {:already_started, _}} -> HWeb.Backend.Finch
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp maybe_prepend_header(headers, name, value, true), do: [{name, value} | headers]
  defp maybe_prepend_header(headers, _name, _value, false), do: headers

  # Req may deliver partial lines or several frames in one chunk. Keep at most
  # one unfinished frame and validate a finite shape before passing it to UI.
  defp workspace_chunk(data, emit) do
    case :binary.split(data, "\n") do
      [rest] when byte_size(rest) <= @max_ndjson_line_bytes ->
        {:more, rest}

      [line, rest] when byte_size(line) <= @max_ndjson_line_bytes ->
        with {:ok, body} <- JSON.decode(line),
             {:ok, frame} <- Wire.workspace_frame(body) do
          case emit.(frame) do
            :halt -> {:stop, {:finished, :halt}}
            :ok when frame.type in ["done", "error"] -> {:stop, {:finished, :ok}}
            :ok -> workspace_chunk(rest, emit)
          end
        else
          _ -> {:stop, {:finished, {:error, :workspace_unavailable}}}
        end

      _ ->
        {:stop, {:finished, {:error, :workspace_unavailable}}}
    end
  end
end
