defmodule H.HTTP.Providers do
  @moduledoc false

  import Plug.Conn

  alias H.Accounts
  alias H.Daemon.Maintenance
  alias H.HTTP.Responses

  def api_keys(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)
    send_login(conn, Accounts.api_keys(opts[:accounts]))
  end

  def put_api_key(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.put_api_key(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def use_api_key(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.use_api_key(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def remove_api_key(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.remove_api_key(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def discover_logins(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)
    send_login(conn, Accounts.discover(opts[:accounts], opts[:codex_account_policy]))
  end

  def start_login(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.start(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def login_operation(conn, action) when action in [:status, :cancel] do
    {_daemon, opts} = Responses.daemon_config(conn)
    send_login(conn, Accounts.operation(opts[:accounts], action, conn.body_params))
  end

  def add_account(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)
    result = Maintenance.admit(opts, fn -> Accounts.add(opts[:accounts], conn.body_params) end)
    send_login(conn, result)
  end

  def activate_account(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.activate(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def remove_account(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.remove(opts[:accounts], conn.body_params)
      end)

    send_login(conn, result)
  end

  def set_credits(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        Accounts.set_codex_credits(
          opts[:accounts],
          conn.body_params,
          opts[:codex_account_policy]
        )
      end)

    send_login(conn, result)
  end

  def get_catalog(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    case Accounts.provider_catalog(opts[:accounts]) do
      {:ok, catalog} ->
        running = opts |> Keyword.get(:compatible_providers, %{}) |> Map.keys() |> Enum.sort()
        send_login(conn, {:ok, Map.put(catalog, :running, running)})

      error ->
        send_login(conn, error)
    end
  end

  def stage_catalog(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        case Accounts.stage_provider(opts[:accounts], conn.body_params) do
          :ok -> {:ok, %{"ok" => true}}
          other -> other
        end
      end)

    send_login(conn, result)
  end

  def remove_catalog(conn) do
    {_daemon, opts} = Responses.daemon_config(conn)

    result =
      Maintenance.admit(opts, fn ->
        case Accounts.remove_provider(opts[:accounts], conn.body_params) do
          :ok -> {:ok, %{"ok" => true}}
          other -> other
        end
      end)

    send_login(conn, result)
  end

  def send_login(conn, result) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case result do
      {:ok, payload} ->
        Responses.send_json(conn, 200, payload)

      {:error, reason} ->
        status =
          case reason do
            reason when reason in [:login_unavailable, :login_not_found] ->
              404

            reason when reason in [:login_busy, :login_request_conflict] ->
              409

            :login_rate_limited ->
              429

            reason
            when reason in [:accounts_unavailable, :account_config_unavailable, :daemon_draining] ->
              503

            _ ->
              422
          end

        Responses.send_json(conn, status, %{"error" => Atom.to_string(reason)})
    end
  end
end
