defmodule H.Auth do
  @moduledoc """
  Owner bearer token and browser session cookie manager backed by a `:protected`
  ETS table and `<data_dir>/auth.token` (`0600`).

  Provides constant-time token/cookie verification via `Plug.Crypto.secure_compare/2`
  and strict `Host` / `Origin` checks against DNS rebinding and CSRF.
  """

  use GenServer

  @default_table :h_auth
  @max_cookies 64
  @max_sign_in_codes 32
  @default_sign_in_code_ttl_ms 60_000

  @doc """
  Starts the auth manager.

  Options:
    * `:data_dir` (required) - root storage directory holding `auth.token`
    * `:name` - GenServer registration name (default `H.Auth`, pass `nil` for unnamed)
    * `:table` - ETS table name (default `:h_auth`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    _data_dir = Keyword.fetch!(opts, :data_dir)
    gen_opts = if name = Keyword.get(opts, :name, __MODULE__), do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Returns the current owner token from ETS.
  """
  @spec owner_token(atom()) :: String.t()
  def owner_token(table \\ @default_table) do
    :ets.lookup_element(table, :owner_token, 2)
  end

  @doc """
  Constant-time comparison of `candidate` against the stored owner token.
  """
  @spec verify_bearer(term(), atom()) :: boolean()
  def verify_bearer(candidate, table \\ @default_table)

  def verify_bearer(candidate, table) when is_binary(candidate) do
    case fetch_owner_token(table) do
      {:ok, stored} -> Plug.Crypto.secure_compare(candidate, stored)
      {:error, :auth_unavailable} -> false
    end
  end

  def verify_bearer(_candidate, _table), do: false

  @doc """
  Verifies `owner_token_candidate` in constant time and, if valid, mints a fresh
  32-byte browser session cookie stored in ETS.
  """
  @spec create_browser_session(term(), GenServer.server(), atom()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def create_browser_session(owner_token_candidate, server \\ __MODULE__, table \\ @default_table)

  def create_browser_session(owner_token_candidate, server, table)
      when is_binary(owner_token_candidate) do
    with {:ok, stored} <- fetch_owner_token(table) do
      if Plug.Crypto.secure_compare(owner_token_candidate, stored) do
        call_auth(server, :create_browser_session)
      else
        {:error, :unauthorized}
      end
    end
  end

  def create_browser_session(_owner_token_candidate, _server, _table),
    do: {:error, :unauthorized}

  @doc """
  Verifies `owner_token_candidate` in constant time and, if valid, mints a fresh
  short-lived single-use browser sign-in code stored in ETS.
  """
  @spec create_sign_in_code(term(), GenServer.server(), atom(), pos_integer()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def create_sign_in_code(
        owner_token_candidate,
        server \\ __MODULE__,
        table \\ @default_table,
        ttl_ms \\ @default_sign_in_code_ttl_ms
      )

  def create_sign_in_code(owner_token_candidate, server, table, ttl_ms)
      when is_binary(owner_token_candidate) and is_integer(ttl_ms) and ttl_ms > 0 do
    with {:ok, stored} <- fetch_owner_token(table) do
      if Plug.Crypto.secure_compare(owner_token_candidate, stored) do
        call_auth(server, {:create_sign_in_code, ttl_ms})
      else
        {:error, :unauthorized}
      end
    end
  end

  def create_sign_in_code(_owner_token_candidate, _server, _table, ttl_ms)
      when is_integer(ttl_ms) and ttl_ms > 0 do
    {:error, :unauthorized}
  end

  @doc """
  Redeems a short-lived single-use sign-in code and, if valid and unexpired,
  deletes the code and mints a fresh 32-byte browser session cookie.
  """
  @spec redeem_sign_in_code(term(), GenServer.server(), atom()) ::
          {:ok, String.t()} | {:error, :unauthorized | :auth_unavailable}
  def redeem_sign_in_code(code_candidate, server \\ __MODULE__, table \\ @default_table)

  def redeem_sign_in_code(code_candidate, server, table)
      when is_binary(code_candidate) and byte_size(code_candidate) > 0 do
    if :ets.whereis(table) == :undefined do
      {:error, :auth_unavailable}
    else
      call_auth(server, {:redeem_sign_in_code, code_candidate})
    end
  end

  def redeem_sign_in_code(_code_candidate, _server, _table), do: {:error, :unauthorized}

  @doc """
  Constant-time comparison of `cookie_candidate` against active browser session cookies.
  """
  @spec verify_cookie(term(), atom()) :: boolean()
  def verify_cookie(cookie_candidate, table \\ @default_table)

  def verify_cookie(cookie_candidate, table) when is_binary(cookie_candidate) do
    table
    |> :ets.match({{:cookie, :"$1"}, :_})
    |> Enum.reduce(false, fn [stored], matched? ->
      if Plug.Crypto.secure_compare(cookie_candidate, stored), do: true, else: matched?
    end)
  rescue
    ArgumentError -> false
  end

  def verify_cookie(_cookie_candidate, _table), do: false

  @doc """
  Validates the HTTP `Host` header against the listener's literal `:bind_address`
  (defaults to loopback literals when omitted). Pass `allow_localhost: true`
  to also accept `localhost:<port>`.
  """
  @spec allowed_host?(term(), pos_integer(), keyword()) :: boolean()
  def allowed_host?(host_header, port, opts \\ [])

  def allowed_host?(host_header, port, opts)
      when is_binary(host_header) and is_integer(port) and port > 0 and is_list(opts) do
    hosts =
      case opts[:bind_address] do
        nil -> ["127.0.0.1", "[::1]"]
        ip -> [to_string(:inet.ntoa(ip))]
      end

    hosts = if opts[:allow_localhost], do: ["localhost" | hosts], else: hosts
    Enum.any?(hosts, &(host_header == "#{&1}:#{port}"))
  end

  def allowed_host?(_host_header, _port, _opts), do: false

  @doc """
  Validates the HTTP `Origin` as an HTTP URL using the same host policy as `allowed_host?/3`.
  """
  @spec allowed_origin?(term(), pos_integer(), keyword()) :: boolean()
  def allowed_origin?(origin_header, port, opts \\ [])

  def allowed_origin?("http://" <> host, port, opts), do: allowed_host?(host, port, opts)

  def allowed_origin?(_origin_header, _port, _opts), do: false

  @impl true
  def init(opts) do
    Process.flag(:sensitive, true)
    data_dir = Keyword.fetch!(opts, :data_dir) |> Path.expand()
    table_name = Keyword.get(opts, :table, @default_table)

    File.mkdir_p!(data_dir)
    File.chmod!(data_dir, 0o700)

    token_path = Path.join(data_dir, "auth.token")
    token = load_or_create_token!(token_path)

    table = :ets.new(table_name, [:set, :protected, :named_table, read_concurrency: true])
    :ets.insert(table, {:owner_token, token})

    {:ok,
     %{
       table: table,
       token_path: token_path,
       cookie_order: :queue.new(),
       code_order: :queue.new()
     }}
  end

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  @impl true
  def handle_call(:create_browser_session, _from, state) do
    {cookie, state} = mint_browser_session(state)
    {:reply, {:ok, cookie}, state}
  end

  def handle_call({:create_sign_in_code, ttl_ms}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = prune_expired_sign_in_codes(state, now)

    code = generate_secret()
    expires_at = now + ttl_ms
    :ets.insert(state.table, {{:sign_in_code, code}, expires_at})

    code_order = :queue.in(code, state.code_order)

    code_order =
      if :queue.len(code_order) > @max_sign_in_codes do
        {{:value, oldest}, rest} = :queue.out(code_order)
        :ets.delete(state.table, {:sign_in_code, oldest})
        rest
      else
        code_order
      end

    {:reply, {:ok, code}, %{state | code_order: code_order}}
  end

  def handle_call({:redeem_sign_in_code, candidate}, _from, state) do
    now = System.monotonic_time(:millisecond)
    state = prune_expired_sign_in_codes(state, now)

    state.table
    |> :ets.match({{:sign_in_code, :"$1"}, :"$2"})
    |> Enum.reduce(nil, fn [stored, expires_at], acc ->
      if Plug.Crypto.secure_compare(candidate, stored) and expires_at > now do
        stored
      else
        acc
      end
    end)
    |> case do
      nil ->
        {:reply, {:error, :unauthorized}, state}

      code ->
        :ets.delete(state.table, {:sign_in_code, code})
        {cookie, state} = mint_browser_session(state)
        {:reply, {:ok, cookie}, state}
    end
  end

  defp mint_browser_session(state) do
    cookie = generate_secret()
    :ets.insert(state.table, {{:cookie, cookie}, true})

    cookie_order = :queue.in(cookie, state.cookie_order)

    cookie_order =
      if :queue.len(cookie_order) > @max_cookies do
        {{:value, oldest}, rest} = :queue.out(cookie_order)
        :ets.delete(state.table, {:cookie, oldest})
        rest
      else
        cookie_order
      end

    {cookie, %{state | cookie_order: cookie_order}}
  end

  defp prune_expired_sign_in_codes(state, now) do
    kept =
      state.code_order
      |> :queue.to_list()
      |> Enum.filter(fn code ->
        case :ets.lookup(state.table, {:sign_in_code, code}) do
          [{_, expires_at}] when expires_at > now ->
            true

          [{_, _expired}] ->
            :ets.delete(state.table, {:sign_in_code, code})
            false

          [] ->
            false
        end
      end)

    %{state | code_order: :queue.from_list(kept)}
  end

  defp fetch_owner_token(table) when is_atom(table) do
    {:ok, :ets.lookup_element(table, :owner_token, 2)}
  rescue
    ArgumentError -> {:error, :auth_unavailable}
  end

  defp call_auth(nil, _msg), do: {:error, :auth_unavailable}

  defp call_auth(server, msg) do
    GenServer.call(server, msg)
  catch
    :exit, _ -> {:error, :auth_unavailable}
  end

  defp load_or_create_token!(token_path) do
    case File.read(token_path) do
      {:ok, content} ->
        token = String.trim(content)

        if token == "" do
          write_new_token!(token_path)
        else
          File.chmod!(token_path, 0o600)
          token
        end

      {:error, :enoent} ->
        write_new_token!(token_path)
    end
  end

  defp write_new_token!(token_path) do
    token = generate_secret()
    tmp_path = token_path <> ".tmp"
    File.write!(tmp_path, token <> "\n")
    File.chmod!(tmp_path, 0o600)
    File.rename!(tmp_path, token_path)
    token
  end

  defp generate_secret do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end
end
