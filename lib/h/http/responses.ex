defmodule H.HTTP.Responses do
  @moduledoc false

  import Plug.Conn

  def daemon_config(conn) do
    opts = conn.assigns[:h_opts] || []
    daemon = Keyword.get(opts, :daemon, H.Daemon)

    daemon_opts =
      if Keyword.get(opts, :use_live_instance_options, false) do
        live_instance_options() || Keyword.get(opts, :daemon_opts, [])
      else
        Keyword.get(opts, :daemon_opts, [])
      end

    {daemon, daemon_opts}
  end

  def send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(payload))
  end

  def send_fs_result(conn, {:ok, payload_map}), do: send_json(conn, 200, payload_map)
  def send_fs_result(conn, {:error, reason}), do: send_fs_error(conn, reason)

  def send_fs_error(conn, :timeout),
    do:
      send_json(conn, 503, %{
        "error" =>
          "Folder access timed out. Check for a macOS permission prompt or an unavailable drive. On macOS, open H → Permissions & Setup before retrying."
      })

  def send_fs_error(conn, reason) when reason in [:eacces, :eperm],
    do:
      send_json(conn, 403, %{
        "error" => "Folder access denied. On macOS, open H → Permissions & Setup."
      })

  def send_fs_error(conn, :not_found),
    do: send_json(conn, 404, %{"error" => "path not found"})

  def send_fs_error(conn, :unknown_environment),
    do: send_json(conn, 404, %{"error" => "unknown environment"})

  def send_fs_error(conn, {:forbidden, msg}),
    do: send_json(conn, 403, %{"error" => msg})

  def send_fs_error(conn, {:bad_request, msg}),
    do: send_json(conn, 422, %{"error" => msg})

  def send_fs_error(conn, reason),
    do: send_session_error(conn, reason)

  def send_route_error(conn, reason, not_found_msg \\ "not found")

  def send_route_error(conn, :not_found, not_found_msg),
    do: send_json(conn, 404, %{"error" => not_found_msg})

  def send_route_error(conn, {:bad_request, msg}, _not_found_msg),
    do: send_json(conn, 422, %{"error" => msg})

  def send_route_error(conn, {:conflict, msg}, _not_found_msg),
    do: send_json(conn, 409, %{"error" => msg})

  def send_route_error(conn, reason, _not_found_msg),
    do: send_session_error(conn, reason)

  def send_session_error(conn, :daemon_draining),
    do: send_json(conn, 503, %{"error" => "daemon is shutting down; retry after restart"})

  def send_session_error(conn, {:quarantined, reason}),
    do: send_json(conn, 503, %{"error" => "session quarantined", "reason" => reason})

  def send_session_error(conn, reason)
      when reason in [
             :workspace_unavailable,
             :harness_unavailable,
             :storage_unavailable,
             :workbench_unavailable
           ],
      do: send_json(conn, 503, %{"error" => Atom.to_string(reason)})

  def send_session_error(conn, _reason),
    do: send_json(conn, 503, %{"error" => "session unavailable"})

  defp live_instance_options do
    H.Daemon.instance_options()
  catch
    :exit, _ -> nil
  end
end
