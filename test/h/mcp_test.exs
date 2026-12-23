defmodule H.MCP.Test do
  use ExUnit.Case, async: true

  alias H.MCP.{Config, HTTP}

  @server %{"url" => "https://example.test/mcp"}

  describe "Config.change/4 and effective/2" do
    test "folder overrides global without walking ancestors; scoped edits" do
      root = Path.join(System.tmp_dir!(), "hi-mcp-#{System.unique_integer([:positive])}")
      home = Path.join(root, "home")
      folder = Path.join(root, "project")
      nested = Path.join(folder, "nested")
      File.mkdir_p!(nested)

      on_exit(fn -> File.rm_rf!(root) end)
      global = Config.global_path(home)
      local = Config.folder_path(folder)
      assert {:ok, _} = Config.change(global, :add, "same", @server)
      assert {:ok, _} = Config.change(local, :add, "same", %{"url" => "https://local.test/mcp"})

      assert {:ok, %{"same" => {%{"url" => "https://local.test/mcp"}, "folder"}}} =
               Config.effective(folder, home)

      assert {:ok, %{"same" => {@server, "global"}}} = Config.effective(nested, home)
      assert {:ok, _} = Config.change(local, :modify, "same", %{"token_env" => "MCP_SECRET"})
      assert {:ok, %{"same" => %{"token_env" => "MCP_SECRET"}}} = Config.load(local)
      assert {:ok, _} = Config.change(local, :remove, "same")
      assert {:ok, %{"same" => {@server, "global"}}} = Config.effective(folder, home)
      assert {:error, _} = Config.change(local, :remove, "same")
    end

    test "symlinked catalog and config directory fail closed" do
      root = Path.join(System.tmp_dir!(), "hi-mcp-link-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      target = Path.join(root, "real")
      File.mkdir!(target)
      File.chmod!(target, 0o700)
      link = Path.join(root, "link")
      File.ln_s!(target, link)

      assert {:error, _} =
               Config.change(Path.join(link, "mcp-servers.json"), :add, "test", @server)

      file = Path.join(target, "mcp-servers.json")
      assert {:ok, _} = Config.change(file, :add, "test", @server)
      assert {:error, _} = Config.load(Path.join(link, "mcp-servers.json"))
      File.ln_s!(file, Path.join(root, "catalog.json"))
      assert {:error, _} = Config.load(Path.join(root, "catalog.json"))
    end
  end

  describe "Config.valid_server?/1" do
    test "rejects non-HTTPS and embedded credentials" do
      for url <- [
            "http://example.test",
            "https://user:pass@example.test",
            "https://example.test:444/mcp",
            "https://example.test/mcp?token=abc",
            "https://example.test/#secret"
          ] do
        refute Config.valid_server?(%{"url" => url})
      end

      assert Config.valid_server?(@server)
    end
  end

  describe "H.MCP.CLI.run/1" do
    test "lifecycle operates on exact folder without contacting endpoint" do
      root = Path.join(System.tmp_dir!(), "hi-mcp-cli-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      assert {:ok, :help} = H.MCP.CLI.run(["--help"])
      assert {:ok, %{"servers" => []}} = H.MCP.CLI.run(["--cwd", root, "servers"])

      assert {:ok, %{"server" => "demo"}} =
               H.MCP.CLI.run(["--cwd", root, "add", "demo", "--url", "https://example.test/mcp"])

      assert {:ok, %{"id" => "demo", "scope" => "folder", "url" => "https://example.test/mcp"}} =
               H.MCP.CLI.run(["--cwd", root, "inspect", "demo"])

      assert {:ok, %{"server" => "demo"}} =
               H.MCP.CLI.run(["--cwd", root, "modify", "demo", "--token-env", "MCP_TEST_TOKEN"])

      assert {:ok, %{"server" => "demo"}} = H.MCP.CLI.run(["--cwd", root, "remove", "demo"])

      assert {:error, "MCP server is not configured"} =
               H.MCP.CLI.run(["--cwd", root, "inspect", "demo"])

      assert {:error, _} =
               H.MCP.CLI.run(["--cwd", root, "add", "bad", "--url", "http://example.test"])
    end
  end

  describe "HTTP.tools/2 and call/4" do
    test "initialization, session, pagination and unique call ID" do
      parent = self()

      http = fn opts ->
        payload = Keyword.fetch!(opts, :json)
        send(parent, {payload, Keyword.fetch!(opts, :headers), opts})

        case {payload["method"], payload["params"]} do
          {"initialize", _} ->
            reply(
              200,
              %{"jsonrpc" => "2.0", "id" => 1, "result" => %{"protocolVersion" => "2025-03-26"}},
              [{"mcp-session-id", "session-1"}]
            )

          {"notifications/initialized", _} ->
            reply(202, "", [])

          {"tools/list", %{"cursor" => "page2"}} ->
            reply(
              200,
              %{"jsonrpc" => "2.0", "id" => 3, "result" => %{"tools" => [%{"name" => "other"}]}},
              []
            )

          {"tools/list", %{}} ->
            reply(
              200,
              %{
                "jsonrpc" => "2.0",
                "id" => 2,
                "result" => %{"tools" => [%{"name" => "go"}], "nextCursor" => "page2"}
              },
              []
            )

          {"tools/call", _} ->
            reply(200, %{"jsonrpc" => "2.0", "id" => 4, "result" => %{"content" => []}}, [])
        end
      end

      assert {:ok, %{"content" => []}} = HTTP.call(@server, "go", %{}, http: http)

      for method <- [
            "initialize",
            "notifications/initialized",
            "tools/list",
            "tools/list",
            "tools/call"
          ] do
        assert_receive {%{"method" => ^method}, headers, opts}
        assert Keyword.fetch!(opts, :retry) == false
        assert Keyword.fetch!(opts, :redirect) == false
        assert is_function(Keyword.fetch!(opts, :into), 2)
        assert {"accept", "application/json"} in headers
        if method != "initialize", do: assert({"mcp-session-id", "session-1"} in headers)
      end
    end

    test "rejects wrong response ID, changed session, SSE, redirects and oversize" do
      for response <- [
            reply(200, %{"jsonrpc" => "2.0", "id" => 9, "result" => %{}}, []),
            reply(
              200,
              %{"jsonrpc" => "2.0", "id" => 1, "result" => %{"protocolVersion" => "2025-03-26"}},
              [{"mcp-session-id", "bad\r\nheader"}]
            ),
            reply(200, "data: {}\n\n", [{"content-type", "text/event-stream"}]),
            reply(302, "", []),
            reply(200, String.duplicate("x", 1_048_577), [])
          ] do
        assert {:error, _} = HTTP.tools(@server, http: fn _ -> response end)
      end
    end

    test "Req sends JSON framing to a fake HTTPS endpoint" do
      parent = self()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        send(
          parent,
          {conn.method, conn.request_path, payload, Plug.Conn.get_req_header(conn, "accept")}
        )

        case payload["method"] do
          "initialize" ->
            conn
            |> Plug.Conn.put_resp_header("mcp-session-id", "s1")
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{
                "jsonrpc" => "2.0",
                "id" => 1,
                "result" => %{"protocolVersion" => "2025-03-26"}
              })
            )

          "notifications/initialized" ->
            conn |> Plug.Conn.send_resp(202, "")

          "tools/list" ->
            conn
            |> Plug.Conn.put_resp_content_type("application/json")
            |> Plug.Conn.send_resp(
              200,
              Jason.encode!(%{"jsonrpc" => "2.0", "id" => 2, "result" => %{"tools" => []}})
            )
        end
      end

      assert {:ok, []} =
               HTTP.tools(@server,
                 http: fn options -> Req.post(Keyword.put(options, :plug, plug)) end
               )

      assert_receive {"POST", "/mcp", %{"method" => "initialize", "id" => 1},
                      ["application/json"]}

      assert_receive {"POST", "/mcp", %{"method" => "notifications/initialized"},
                      ["application/json"]}

      assert_receive {"POST", "/mcp", %{"method" => "tools/list", "id" => 2},
                      ["application/json"]}
    end

    test "credential is sent only as bearer and mismatched session fails" do
      parent = self()
      env = "HI_MCP_TEST_TOKEN_29291"
      System.put_env(env, "temporary-test-token")
      on_exit(fn -> System.delete_env(env) end)

      http = fn opts ->
        payload = Keyword.fetch!(opts, :json)
        send(parent, {payload["method"], Keyword.fetch!(opts, :headers)})

        case payload["method"] do
          "initialize" ->
            reply(
              200,
              %{"jsonrpc" => "2.0", "id" => 1, "result" => %{"protocolVersion" => "2025-03-26"}},
              [{"mcp-session-id", "first"}]
            )

          "notifications/initialized" ->
            reply(202, "", [])

          "tools/list" ->
            reply(200, %{"jsonrpc" => "2.0", "id" => 2, "result" => %{"tools" => []}}, [
              {"mcp-session-id", "different"}
            ])
        end
      end

      assert {:error, "invalid MCP session ID"} =
               HTTP.tools(Map.put(@server, "token_env", env), http: http)

      assert_receive {"initialize", headers}
      assert {"authorization", "Bearer temporary-test-token"} in headers
      refute Enum.any?(headers, &(elem(&1, 0) == "mcp-session-id"))
      assert_receive {"notifications/initialized", headers}
      assert {"mcp-session-id", "first"} in headers
      assert_receive {"tools/list", headers}
      assert {"mcp-session-id", "first"} in headers
    end

    test "unsupported protocol version and non-JSON responses fail closed" do
      old = fn _ ->
        reply(
          200,
          %{"jsonrpc" => "2.0", "id" => 1, "result" => %{"protocolVersion" => "2024-11-05"}},
          []
        )
      end

      assert {:error, "unsupported MCP protocol version"} = HTTP.tools(@server, http: old)

      html = fn _ ->
        reply(200, "<html>not an MCP endpoint</html>", [{"content-type", "text/html"}])
      end

      assert {:error, "unsupported MCP response content type (JSON required; SSE unsupported)"} =
               HTTP.tools(@server, http: html)
    end

    test "bounded response callback halts before buffering excess bytes" do
      http = fn opts ->
        into = Keyword.fetch!(opts, :into)
        req = %Req.Request{}
        resp = %Req.Response{body: ""}

        assert {:cont, {^req, resp}} =
                 into.({:data, String.duplicate("x", 1_048_576)}, {req, resp})

        assert {:halt, {^req, %Req.Response{body: :too_large} = resp}} =
                 into.({:data, "x"}, {req, resp})

        {:ok, resp}
      end

      assert {:error, "MCP response too large or malformed"} = HTTP.tools(@server, http: http)
    end

    test "missing credential fails before any network request" do
      assert {:error, "MCP credential unavailable"} =
               HTTP.tools(Map.put(@server, "token_env", "HI_MCP_TEST_UNSET_29291"),
                 http: fn _ -> flunk("request sent") end
               )
    end
  end

  defp reply(status, body, headers) do
    body = if is_map(body), do: Jason.encode!(body), else: body

    headers =
      if status == 200 and not Enum.any?(headers, &(elem(&1, 0) == "content-type")),
        do: [{"content-type", "application/json"} | headers],
        else: headers

    {:ok, %Req.Response{status: status, body: body, headers: Req.Fields.new(headers)}}
  end
end
