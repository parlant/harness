defmodule Extensions.EditorHost.Broker.Endpoint.Router do
  @moduledoc false
  use Plug.Router, copy_opts_to_assign: :broker_opts

  plug(:check_local_host)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: JSON,
    length: 131_072
  )

  plug(:match)
  plug(:dispatch)

  post "/editor-host/v1/connect" do
    broker = conn.assigns[:broker_opts][:broker]
    body = if is_map(conn.body_params), do: conn.body_params, else: %{}
    token = Map.get(body, "grant_token")

    if is_binary(token) do
      case Extensions.EditorHost.Broker.claim_grant(
             token,
             self(),
             body,
             server: broker
           ) do
        {:ok, claimed} ->
          conn =
            conn
            |> put_resp_content_type("text/event-stream")
            |> put_resp_header("cache-control", "no-cache")
            |> send_chunked(200)

          case chunk(conn, "event: connected\ndata: #{JSON.encode!(claimed)}\n\n") do
            {:ok, conn} -> stream_host_loop(conn)
            {:error, _} -> conn
          end

        {:error, reason} ->
          send_json(conn, 401, %{"error" => to_string(reason)})
      end
    else
      send_json(conn, 400, %{"error" => "missing_grant_token"})
    end
  end

  post "/editor-host/v1/invocations/:invocation_id/result" do
    broker = conn.assigns[:broker_opts][:broker]
    body = if is_map(conn.body_params), do: conn.body_params, else: %{}
    gen = Map.get(body, "host_generation")

    if is_integer(gen) and gen > 0 do
      case Extensions.EditorHost.Broker.complete_invocation(
             invocation_id,
             gen,
             body,
             server: broker
           ) do
        :ok -> send_json(conn, 200, %{"status" => "accepted"})
        {:error, reason} -> send_json(conn, 409, %{"error" => to_string(reason)})
      end
    else
      send_json(conn, 422, %{"error" => "invalid_host_generation"})
    end
  end

  match _ do
    send_json(conn, 404, %{"error" => "not_found"})
  end

  defp stream_host_loop(conn) do
    receive do
      {:editor_host_invoke, payload} ->
        frame = "event: invoke\ndata: #{JSON.encode!(payload)}\n\n"

        case chunk(conn, frame) do
          {:ok, conn} -> stream_host_loop(conn)
          {:error, _} -> conn
        end
    after
      15_000 ->
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> stream_host_loop(conn)
          {:error, _} -> conn
        end
    end
  end

  defp check_local_host(conn, _opts) do
    unix? =
      match?({:local, _}, conn.remote_ip) or
        conn.remote_ip == :unspec or
        match?({:unspec, _}, conn.remote_ip)

    if unix? do
      put_resp_header(conn, "x-content-type-options", "nosniff")
    else
      port = conn.port

      case get_req_header(conn, "host") do
        [host] ->
          if host in ["127.0.0.1:#{port}", "[::1]:#{port}", "localhost:#{port}"] do
            put_resp_header(conn, "x-content-type-options", "nosniff")
          else
            conn |> send_json(421, %{"error" => "invalid_host"}) |> halt()
          end

        _ ->
          conn |> send_json(421, %{"error" => "invalid_host"}) |> halt()
      end
    end
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(payload))
  end
end
