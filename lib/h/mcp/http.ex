defmodule H.MCP.HTTP do
  @moduledoc """
  Short-lived HTTPS MCP client for JSON-returning endpoints. An invocation
  negotiates, discovers, and optionally calls one tool. No transport retries.
  """

  @protocol "2025-03-26"
  @limit 1_048_576
  @timeout 10_000

  def tools(server, opts \\ []) do
    with_client(
      server,
      fn request ->
        with {:ok, tools, _next_id} <- list_tools(request), do: {:ok, tools}
      end,
      opts
    )
  end

  def call(server, name, args, opts \\ []) when is_binary(name) and is_map(args) do
    with_client(
      server,
      fn request ->
        with {:ok, tools, next_id} <- list_tools(request),
             :ok <- ensure_advertised_tool(tools, name),
             {:ok, result, _} <-
               rpc(request, next_id, "tools/call", %{"name" => name, "arguments" => args}) do
          {:ok, result}
        end
      end,
      opts
    )
  end

  defp ensure_advertised_tool(tools, name) do
    if Enum.any?(tools, &(Map.get(&1, "name") == name)),
      do: :ok,
      else: {:error, "tool not advertised by this MCP server"}
  end

  defp with_client(server, fun, opts) do
    if H.MCP.Config.valid_server?(server) do
      url = server["url"]
      token_env = server["token_env"]
      token = if is_binary(token_env), do: System.get_env(token_env)

      if not is_nil(token_env) and not valid_bearer_token?(token) do
        {:error, "MCP credential unavailable"}
      else
        start_client(url, token, fun, opts)
      end
    else
      {:error, "invalid HTTPS MCP server"}
    end
  end

  defp valid_bearer_token?(token) when is_binary(token) and token != "" do
    not String.contains?(token, ["\r", "\n", "\0"])
  end

  defp valid_bearer_token?(_), do: false

  defp start_client(url, token, fun, opts) do
    headers = [
      {"content-type", "application/json"},
      {"accept", "application/json"},
      {"accept-encoding", "identity"}
    ]

    headers =
      if is_binary(token) and token != "",
        do: [{"authorization", "Bearer #{token}"} | headers],
        else: headers

    http = Keyword.get(opts, :http, &Req.post/1)
    request = %{url: url, headers: headers, session: nil, http: http}

    case rpc(request, 1, "initialize", %{
           "protocolVersion" => @protocol,
           "capabilities" => %{},
           "clientInfo" => %{"name" => "hi-mcp", "version" => "0.1"}
         }) do
      {:ok, %{"protocolVersion" => @protocol}, session} ->
        request = %{request | session: session}

        case notify(request) do
          :ok -> fun.(request)
          {:error, _} = error -> error
        end

      {:ok, _, _} ->
        {:error, "unsupported MCP protocol version"}

      {:error, _} = error ->
        error
    end
  end

  defp list_tools(request), do: list_tools(request, nil, [], 0)

  defp list_tools(_request, _cursor, _tools, 8), do: {:error, "MCP pagination limit exceeded"}

  defp list_tools(request, cursor, tools, pages) do
    params = if cursor, do: %{"cursor" => cursor}, else: %{}

    case rpc(request, pages + 2, "tools/list", params) do
      {:ok, %{"tools" => page} = result, _} when is_list(page) ->
        combined = tools ++ page

        cond do
          length(combined) > 256 or byte_size(Jason.encode!(combined)) > @limit ->
            {:error, "MCP tools exceed limit"}

          not Enum.all?(combined, &(is_map(&1) and is_binary(Map.get(&1, "name")))) ->
            {:error, "invalid MCP tool descriptor"}

          is_nil(result["nextCursor"]) ->
            {:ok, combined, pages + 3}

          is_binary(result["nextCursor"]) and byte_size(result["nextCursor"]) <= 512 and
              result["nextCursor"] != cursor ->
            list_tools(request, result["nextCursor"], combined, pages + 1)

          true ->
            {:error, "invalid MCP pagination cursor"}
        end

      {:ok, _, _} ->
        {:error, "invalid MCP tools/list response"}

      {:error, _} = error ->
        error
    end
  end

  defp notify(request) do
    payload = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}

    case post(request, payload) do
      {:ok, 202, "", headers} ->
        case validate_session(request, headers) do
          {:ok, _} -> :ok
          error -> error
        end

      {:ok, status, "", headers} when status in 200..299 ->
        case validate_session(request, headers) do
          {:ok, _} -> :ok
          error -> error
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, "MCP initialization notification rejected"}
    end
  end

  defp rpc(request, id, method, params) do
    payload = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}

    case post(request, payload) do
      {:ok, 200, body, response} ->
        with {:ok, value} <- decode_body(body, response),
             :ok <- ensure_rpc_envelope(value, id),
             {:ok, result} <- extract_rpc_result(value),
             {:ok, session} <- validate_session(request, response) do
          {:ok, result, session}
        end

      {:ok, _status, _body, _headers} ->
        {:error, "MCP HTTP request rejected"}

      {:error, _} = error ->
        error
    end
  end

  defp post(request, payload) do
    headers =
      if request.session,
        do: [{"mcp-session-id", request.session} | request.headers],
        else: request.headers

    try do
      case request.http.(
             url: request.url,
             headers: headers,
             json: payload,
             retry: false,
             redirect: false,
             decode_body: false,
             raw: true,
             into: fn {:data, chunk}, {req, resp} ->
               body = resp.body || ""

               if byte_size(body) + byte_size(chunk) > @limit do
                 {:halt, {req, %{resp | body: :too_large}}}
               else
                 {:cont, {req, %{resp | body: body <> chunk}}}
               end
             end,
             connect_options: [timeout: @timeout],
             request_timeout: @timeout,
             receive_timeout: @timeout
           ) do
        {:ok, %Req.Response{status: status, body: body} = response}
        when is_binary(body) and byte_size(body) <= @limit ->
          {:ok, status, body, response}

        {:ok, %Req.Response{status: status, body: nil} = response} ->
          {:ok, status, "", response}

        {:ok, _} ->
          {:error, "MCP response too large or malformed"}

        {:error, _} ->
          {:error, "MCP transport failed (effect may have happened)"}
      end
    rescue
      _ -> {:error, "MCP transport failed (effect may have happened)"}
    end
  end

  defp validate_session(request, response) do
    case Req.Response.get_header(response, "mcp-session-id") do
      [] ->
        {:ok, request.session}

      [id] when is_binary(id) and byte_size(id) in 1..256 ->
        if String.match?(id, ~r/\A[\x21-\x7e]+\z/) and
             (is_nil(request.session) or id == request.session),
           do: {:ok, id},
           else: {:error, "invalid MCP session ID"}

      _ ->
        {:error, "invalid MCP session ID"}
    end
  end

  defp decode_body(body, headers) do
    content_type = header(headers, "content-type") || ""

    cond do
      String.starts_with?(content_type, "application/json") ->
        case Jason.decode(body) do
          {:ok, value} when is_map(value) -> {:ok, value}
          _ -> {:error, "invalid MCP JSON response"}
        end

      true ->
        {:error, "unsupported MCP response content type (JSON required; SSE unsupported)"}
    end
  end

  defp ensure_rpc_envelope(%{"jsonrpc" => "2.0", "id" => id}, id), do: :ok
  defp ensure_rpc_envelope(_, _), do: {:error, "mismatched MCP response ID or envelope"}

  defp extract_rpc_result(%{"error" => nil, "result" => result}) when is_map(result),
    do: {:ok, result}

  defp extract_rpc_result(%{"result" => result} = value)
       when is_map(result) and not is_map_key(value, "error"),
       do: {:ok, result}

  defp extract_rpc_result(_), do: {:error, "invalid MCP response or server error"}

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()
end
