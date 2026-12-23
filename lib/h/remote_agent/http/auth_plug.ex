defmodule H.RemoteAgent.HTTP.AuthPlug do
  @moduledoc false
  @behaviour Plug

  import Plug.Conn

  @json_parser Plug.Parsers.init(
                 parsers: [:json],
                 pass: ["application/json"],
                 json_decoder: JSON,
                 length: 8_000_000
               )

  @impl true
  def init(opts) when is_list(opts), do: opts

  @impl true
  def call(conn, opts) do
    expected_digest = Keyword.fetch!(opts, :token_digest)

    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    if bearer_matches?(conn, expected_digest) do
      parse_body_if_mutating(conn)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(401, JSON.encode_to_iodata!(%{"error" => "unauthorized"}))
      |> halt()
    end
  end

  defp bearer_matches?(conn, expected_digest) do
    case get_req_header(conn, "authorization") do
      [header] ->
        case String.split(header, " ", parts: 2) do
          [scheme, provided] when byte_size(provided) > 0 ->
            if String.downcase(scheme) == "bearer" do
              provided_digest = :crypto.hash(:sha256, provided)
              Plug.Crypto.secure_compare(provided_digest, expected_digest)
            else
              false
            end

          _ ->
            false
        end

      _ ->
        false
    end
  end

  defp parse_body_if_mutating(%Plug.Conn{method: method} = conn)
       when method in ["POST", "PUT", "PATCH", "DELETE"] do
    case get_req_header(conn, "content-type") do
      [ct | _] ->
        case Plug.Conn.Utils.content_type(ct) do
          {:ok, "application", "json", _} ->
            parse_json_body(conn)

          _ ->
            send_error_halt(conn, 415, "expected application/json")
        end

      [] ->
        case read_body(conn, length: 1) do
          {:ok, "", conn} -> %{conn | body_params: %{}}
          _ -> send_error_halt(conn, 415, "expected application/json")
        end
    end
  end

  defp parse_body_if_mutating(conn), do: conn

  defp parse_json_body(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn) do
    Plug.Parsers.call(conn, @json_parser)
  rescue
    Plug.Parsers.RequestTooLargeError ->
      send_error_halt(conn, 413, "request too large")

    Plug.Parsers.ParseError ->
      send_error_halt(conn, 400, "invalid json")

    Plug.Parsers.BadEncodingError ->
      send_error_halt(conn, 400, "invalid utf-8 encoding")

    Plug.Parsers.UnsupportedMediaTypeError ->
      send_error_halt(conn, 415, "expected application/json")

    Plug.BadRequestError ->
      send_error_halt(conn, 400, "bad request")

    Plug.TimeoutError ->
      send_error_halt(conn, 408, "request timeout")
  end

  defp parse_json_body(conn), do: conn

  defp send_error_halt(conn, status, msg) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(%{"error" => msg}))
    |> halt()
  end
end
