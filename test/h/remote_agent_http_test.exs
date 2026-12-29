defmodule H.RemoteAgent.HTTPTest do
  use ExUnit.Case, async: false

  alias H.ExecutionEnv
  alias H.ExecutionEnv.Remote
  alias H.RemoteAgent
  alias H.RemoteAgent.{Client, HTTP}

  setup_all do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)
    :ok
  end

  defmodule ConformanceRunner do
    use ExUnit.Case, async: false

    setup_all do
      {:ok, _} = Application.ensure_all_started(:bandit)
      {:ok, _} = Application.ensure_all_started(:req)
      :ok
    end

    use H.ExecutionEnv.Conformance,
      factory: fn tmp_dir ->
        token = "conf-token-#{System.unique_integer([:positive])}"

        sup =
          ExUnit.Callbacks.start_supervised!(
            {H.RemoteAgent.HTTP, cwd: tmp_dir, id: "http-conformance", token: token, port: 0}
          )

        url = H.RemoteAgent.HTTP.endpoint_url(sup)
        {:ok, env} = H.ExecutionEnv.Remote.connect_http(url, tmp_dir, token: token)
        env
      end
  end

  setup do
    rand = :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)

    tmp_dir =
      Path.join(
        "/private/tmp",
        "h-remote-http-#{System.unique_integer([:positive, :monotonic])}-#{rand}"
      )
      |> Path.expand()

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    token = "secret-bearer-token-#{rand}"
    sup = start_supervised!({HTTP, cwd: tmp_dir, id: "http-test", token: token, port: 0})
    url = HTTP.endpoint_url(sup)
    client = Client.new(url, token: token)

    {:ok, tmp_dir: tmp_dir, sup: sup, url: url, token: token, client: client}
  end

  describe "H.RemoteAgent.Client Inspect redaction" do
    test "redacts bearer token via %H.Credentials.Redacted{}", %{client: client, token: token} do
      inspected = inspect(client)
      assert inspected =~ "#H.Credentials.Redacted<[REDACTED]>"
      refute inspected =~ token
    end
  end

  describe "H.RemoteAgent.HTTP bearer authentication and endpoints" do
    test "rejects missing and wrong bearer tokens with 401 and cache-control: no-store", %{
      url: url,
      tmp_dir: tmp_dir
    } do
      unauth = Req.get!("#{url}/v1/descriptor", retry: false)
      assert unauth.status == 401
      assert Req.Response.get_header(unauth, "cache-control") == ["no-store"]
      assert unauth.body == %{"error" => "unauthorized"}

      wrong =
        Req.post!("#{url}/v1/fs/resolve_path",
          headers: [{"authorization", "Bearer wrong-token"}],
          json: %{"path" => "a.txt"},
          retry: false
        )

      assert wrong.status == 401
      assert Req.Response.get_header(wrong, "cache-control") == ["no-store"]

      assert {:error, :unauthorized} =
               Remote.connect_http(url, tmp_dir, token: "wrong-token")
    end

    test "supports descriptor, cwd, base64 binary fs ops, and RemoteAgent delegation", %{
      client: client,
      tmp_dir: tmp_dir
    } do
      assert %{id: "http-test", kind: "remote", cwd: ^tmp_dir} = RemoteAgent.descriptor(client)
      assert RemoteAgent.cwd(client) == tmp_dir

      bin = <<0, 1, 2, 255, 254, 128, 10, 13, 42>>
      assert :ok = RemoteAgent.write_file(client, "raw/bytes.bin", bin)
      assert {:ok, ^bin} = RemoteAgent.read_file_bytes(client, "raw/bytes.bin")

      File.write!(Path.join(tmp_dir, "large.txt"), String.duplicate("x", 70_000))

      assert {:ok, %{bytes: bytes, offset: 0, eof?: false}} =
               RemoteAgent.read_file_range(client, "large.txt", offset: 0, max_bytes: 65_536)

      assert byte_size(bytes) == 65_536

      assert {:error, :invalid_offset} =
               RemoteAgent.read_file_range(client, "large.txt", offset: -1, max_bytes: 65_536)

      assert {:ok, "/virtual/remote/src/app.ex"} =
               RemoteAgent.resolve_path(client, "src/../src/app.ex", cwd: "/virtual/remote")

      sub = Path.join(tmp_dir, "workspace")
      File.mkdir_p!(sub)
      assert {:ok, ^sub} = RemoteAgent.bind_cwd(client, "workspace")
      assert {:ok, ^sub} = RemoteAgent.canonical_path(client, ".", cwd: sub)
    end

    test "returns error when remote agent is unreachable or down" do
      {:error, {:agent_down, _}} =
        Remote.connect_http("http://127.0.0.1:1", "/tmp", token: "tok")
    end

    test "supports both TCP HTTP and Unix domain socket concurrently when both configured", %{
      tmp_dir: tmp_dir,
      token: token
    } do
      sock_path = Path.join(tmp_dir, "both.sock")

      sup =
        start_supervised!(
          {HTTP, cwd: tmp_dir, id: "both-test", token: token, port: 0, socket_path: sock_path},
          id: :both_http_agent
        )

      url = HTTP.endpoint_url(sup)
      assert is_binary(url)
      assert File.exists?(sock_path)

      {:ok, tcp_env} = Remote.connect_http(url, tmp_dir, token: token)
      {:ok, uds_env} = Remote.connect_http([unix_socket: sock_path], tmp_dir, token: token)

      :ok = ExecutionEnv.write_file(tcp_env, "shared.txt", "hello-both\n")
      assert {:ok, %{lines: ["hello-both"]}} = ExecutionEnv.read_file_lines(uds_env, "shared.txt")
    end

    test "supports Unix domain socket transport via connect_http/3 and env_spec_for_http/3", %{
      tmp_dir: tmp_dir,
      token: token
    } do
      sock_path = Path.join(tmp_dir, "agent.sock")

      _uds_sup =
        start_supervised!(
          {HTTP,
           cwd: tmp_dir, id: "uds-test", token: token, ip: nil, port: nil, socket_path: sock_path},
          id: :uds_http_agent
        )

      assert File.exists?(sock_path)
      assert Bitwise.band(File.stat!(sock_path).mode, 0o777) == 0o600

      {:ok, env} = Remote.connect_http([unix_socket: sock_path], tmp_dir, token: token)
      assert ExecutionEnv.env_id(env) == "uds-test"
      assert ExecutionEnv.kind(env) == "remote"

      :ok = ExecutionEnv.write_file(env, "uds.txt", "via-uds\n")
      assert {:ok, %{lines: ["via-uds"]}} = ExecutionEnv.read_file_lines(env, "uds.txt")

      assert {:ok, %{exit_code: 0, output: "uds-ok"}} =
               ExecutionEnv.exec(env, {:shell, "printf uds-ok"})

      spec =
        Remote.env_spec_for_http("uds.env", [unix_socket: sock_path],
          token: token,
          default_cwd: tmp_dir
        )

      assert %{id: "uds.env", kind: "remote", default_cwd: ^tmp_dir} = spec
      built = spec.build.(tmp_dir)
      assert ExecutionEnv.env_id(built) == "uds.env"

      assert {:ok, %{exit_code: 0, output: "spec-ok"}} =
               ExecutionEnv.exec(built, {:shell, "printf spec-ok"})
    end
  end

  describe "fencing, heartbeats, abort, and stream disconnect PGID reaping" do
    test "returns 409 stale_fence before spawning any OS process on duplicate or older fences", %{
      url: url,
      token: token,
      client: client,
      tmp_dir: tmp_dir
    } do
      marker = Path.join(tmp_dir, "should-not-exist")

      assert {:ok, %{exit_code: 0, output: "first"}} =
               RemoteAgent.exec(client, {:shell, "printf first"},
                 session_id: "s-http-1",
                 incarnation: 2,
                 task_id: 10,
                 attempt_id: 2
               )

      # Direct HTTP call verifies 409 status + "stale_fence" and no process side effect
      dup_resp =
        Req.post!("#{url}/v1/exec/stream",
          headers: [{"authorization", "Bearer #{token}"}],
          json: %{
            "command" => %{"type" => "shell", "command" => "touch #{marker}; echo dup"},
            "fence" => %{
              "session_id" => "s-http-1",
              "incarnation" => 2,
              "task_id" => 10,
              "attempt_id" => 2
            }
          },
          retry: false
        )

      assert dup_resp.status == 409
      assert dup_resp.body == %{"error" => "stale_fence"}
      refute File.exists?(marker)

      # Older attempt and older incarnation also rejected with :stale_fence
      assert {:error, :stale_fence} =
               RemoteAgent.exec(client, {:shell, "touch #{marker}"},
                 session_id: "s-http-1",
                 incarnation: 2,
                 task_id: 10,
                 attempt_id: 1
               )

      assert {:error, :stale_fence} =
               RemoteAgent.exec(client, {:shell, "touch #{marker}"},
                 session_id: "s-http-1",
                 incarnation: 1,
                 task_id: 99,
                 attempt_id: 1
               )

      refute File.exists?(marker)
    end

    test "active heartbeat loop keeps execution alive past initial lease_ms", %{
      url: url,
      token: token
    } do
      client = Client.new(url, token: token, lease_ms: 250, heartbeat_ms: 50)
      parent = self()

      assert {:ok, %{exit_code: 0, output: output}} =
               RemoteAgent.exec(
                 client,
                 {:shell, "echo step1; sleep 0.6; printf step2"},
                 session_id: "s-hb",
                 incarnation: 1,
                 task_id: 1,
                 attempt_id: 1,
                 on_output: fn chunk -> send(parent, {:chunk, chunk}) end
               )

      assert_receive {:chunk, "step1\n"}, 2_000
      assert output == "step1\nstep2"
      assert RemoteAgent.active_fences(client) == []
    end

    test "lease expiry without renewal reaps remote grandchild PGID", %{url: url, token: token} do
      # Use direct HTTP stream request without client heartbeat so the server lease expires
      resp =
        Req.post!("#{url}/v1/exec/stream",
          headers: [{"authorization", "Bearer #{token}"}],
          json: %{
            "command" => %{
              "type" => "shell",
              "command" => "sleep 120 & echo child_pid=$!; sleep 120"
            },
            "fence" => %{
              "session_id" => "s-exp",
              "incarnation" => 1,
              "task_id" => 1,
              "attempt_id" => 1
            },
            "lease_ms" => 150,
            "timeout_ms" => 10_000
          },
          into: :self,
          retry: false
        )

      assert resp.status == 200
      frames = read_all_ndjson_frames(resp)
      output = collect_output(frames)
      [_, child_pid] = Regex.run(~r/child_pid=(\d+)/, output)

      terminal = List.last(frames)
      assert terminal["type"] == "error"
      assert terminal["error"]["reason"] == "lease_expired"

      assert {_, status} = System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)
      assert status != 0
    end

    test "abort_ref cancels active exec via POST /v1/exec/abort and reaps PGID", %{
      client: client
    } do
      parent = self()
      abort_ref = make_ref()

      task =
        Task.async(fn ->
          RemoteAgent.exec(
            client,
            {:shell, "sleep 120 & echo child_pid=$!; sleep 120"},
            session_id: "s-abort-http",
            incarnation: 1,
            task_id: 1,
            attempt_id: 1,
            timeout_ms: 10_000,
            abort_ref: abort_ref,
            on_output: fn chunk -> send(parent, {:chunk, chunk}) end
          )
        end)

      child_pid = receive_child_pid!()
      assert [{"s-abort-http", 1, 1, 1}] = RemoteAgent.active_fences(client)

      send(task.pid, {:abort_exec, abort_ref})

      assert {:error, %{reason: :aborted, output: output}} = Task.await(task, 5_000)
      assert String.contains?(output, "child_pid=#{child_pid}")
      assert {_, status} = System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)
      assert status != 0
      assert RemoteAgent.active_fences(client) == []
    end

    test "HTTP stream socket disconnect immediately aborts and reaps remote PGID", %{
      url: url,
      token: token,
      client: client
    } do
      parent = self()

      {caller_pid, caller_mon} =
        spawn_monitor(fn ->
          resp =
            Req.post!("#{url}/v1/exec/stream",
              headers: [{"authorization", "Bearer #{token}"}],
              json: %{
                "command" => %{
                  "type" => "shell",
                  "command" => "sleep 120 & echo child_pid=$!; sleep 120"
                },
                "fence" => %{
                  "session_id" => "s-disc",
                  "incarnation" => 1,
                  "task_id" => 1,
                  "attempt_id" => 1
                },
                "lease_ms" => 30_000,
                "timeout_ms" => 30_000
              },
              into: :self,
              retry: false
            )

          send(parent, {:stream_started, resp})

          Stream.repeatedly(fn ->
            receive do
              msg ->
                case Req.parse_message(resp, msg) do
                  {:ok, parts} ->
                    Enum.each(parts, fn
                      {:data, chunk} ->
                        for line <- String.split(chunk, "\n", trim: true) do
                          case JSON.decode(line) do
                            {:ok, %{"type" => "output", "data_b64" => b64}} ->
                              send(parent, {:chunk, Base.decode64!(b64)})

                            _ ->
                              :ok
                          end
                        end

                      _ ->
                        :ok
                    end)

                  _ ->
                    :ok
                end
            end
          end)
          |> Stream.run()
        end)

      assert_receive {:stream_started, _resp}, 2_000
      child_pid = receive_child_pid!()

      # Kill client process mid-stream -> socket closes -> server must reap child PGID promptly
      Process.exit(caller_pid, :kill)
      assert_receive {:DOWN, ^caller_mon, :process, ^caller_pid, :killed}, 2_000

      wait_until(fn -> RemoteAgent.active_fences(client) == [] end, 3_000)
      assert {_, status} = System.cmd("/bin/kill", ["-0", child_pid], stderr_to_stdout: true)
      assert status != 0
    end
  end

  defp receive_child_pid!(acc \\ "") do
    receive do
      {:chunk, chunk} ->
        combined = acc <> chunk

        case Regex.run(~r/child_pid=(\d+)/, combined) do
          [_, pid] -> pid
          nil -> receive_child_pid!(combined)
        end
    after
      2_000 ->
        flunk("did not receive child_pid within timeout, got: #{inspect(acc)}")
    end
  end

  defp read_all_ndjson_frames(resp, buffer \\ "", acc \\ []) do
    %{body: %Req.Response.Async{ref: ref}} = resp

    receive do
      {^ref, _} = msg ->
        case Req.parse_message(resp, msg) do
          {:ok, parts} ->
            {next_buf, next_acc, done?} =
              Enum.reduce(parts, {buffer, acc, false}, fn
                {:data, chunk}, {buf, frames, d?} ->
                  {rem_buf, new_frames} = parse_lines(buf <> chunk)
                  {rem_buf, frames ++ new_frames, d?}

                :done, {buf, frames, _} ->
                  {_, tail_frames} = parse_lines(buf <> "\n")
                  {"", frames ++ tail_frames, true}

                _, state ->
                  state
              end)

            if done?, do: next_acc, else: read_all_ndjson_frames(resp, next_buf, next_acc)

          {:error, reason} ->
            flunk("stream error: #{inspect(reason)}")
        end
    after
      5_000 ->
        flunk("timed out reading NDJSON frames")
    end
  end

  defp parse_lines(buf) do
    case String.split(buf, "\n") do
      [single] ->
        {single, []}

      parts ->
        {rest, complete} = List.pop_at(parts, -1)

        decoded =
          complete
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(&JSON.decode!/1)

        {rest, decoded}
    end
  end

  defp collect_output(frames) do
    frames
    |> Enum.filter(&(&1["type"] == "output"))
    |> Enum.map_join("", fn %{"data_b64" => b64} -> Base.decode64!(b64) end)
  end

  describe "HTTP supervisor boundaries, token redaction, agent_down 503 parity, and malformed wire handling" do
    test "validates HTTP supervisor options and omits plaintext bearer token from supervisor state" do
      for bad_opts <- [
            [token: ""],
            [token: "   "],
            [token: 123],
            [token: "valid-secret", ip: nil],
            [token: "valid-secret", port: -1],
            [token: "valid-secret", port: 70_000],
            [token: "valid-secret", env: :invalid_env]
          ] do
        assert_raise ArgumentError, fn -> RemoteAgent.HTTP.init(bad_opts) end
      end

      secret = "ultra-secret-remote-bearer-token-777"

      sup =
        start_supervised!(
          {RemoteAgent.HTTP,
           token: %H.Credentials.Redacted{value: secret}, port: 0, id: "redacted-http"},
          id: :redacted_http_sup
        )

      refute inspect(:sys.get_state(sup)) =~ secret
      refute inspect(:sys.get_status(sup)) =~ secret
      url = RemoteAgent.HTTP.endpoint_url(sup)
      client = RemoteAgent.Client.new(url, token: %H.Credentials.Redacted{value: secret})
      assert %{id: "redacted-http"} = RemoteAgent.descriptor(client)
    end

    test "returns 503 agent_down across GET and POST routes when ETS agent handle is empty and round-trips to {:agent_down, _}" do
      token = "router-down-token"
      table = :ets.new(:empty_remote_agent_table, [:set, :public])

      router_opts = [
        agent: {:ets, table},
        token_digest: :crypto.hash(:sha256, token)
      ]

      listener =
        start_supervised!(
          {Bandit,
           plug: {H.RemoteAgent.HTTP.Router, router_opts},
           ip: {127, 0, 0, 1},
           port: 0,
           startup_log: false},
          id: :down_router_bandit
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
      url = "http://127.0.0.1:#{port}"
      client = RemoteAgent.Client.new(url, token: token)

      assert {:error, {:agent_down, _}} = RemoteAgent.Client.fetch_descriptor(client)
      assert {:error, {:agent_down, _}} = RemoteAgent.bind_cwd(client, "/tmp")
      assert {:error, {:agent_down, _}} = RemoteAgent.resolve_path(client, "a.txt")
      assert {:error, {:agent_down, _}} = RemoteAgent.read_file_bytes(client, "a.txt")
      assert {:error, {:agent_down, _}} = RemoteAgent.write_file(client, "a.txt", "hi")
      assert {:error, {:agent_down, _}} = RemoteAgent.exec(client, {:shell, "echo hi"})
    end

    test "rejects malformed HTTP requests, bad fences, and auto-fence JSON encoding on /v1/exec/fences",
         %{url: url, token: token} do
      auth = [{"authorization", "Bearer #{token}"}]

      # Bad auth headers -> 401
      for hdrs <- [
            [],
            [{"authorization", "Basic abc"}],
            [{"authorization", "Bearer"}],
            [{"authorization", "Bearer    "}]
          ] do
        assert Req.get!("#{url}/v1/descriptor", headers: hdrs, retry: false).status == 401
      end

      # Case-insensitive Bearer scheme succeeds
      assert Req.get!("#{url}/v1/descriptor",
               headers: [{"authorization", "bEaReR #{token}"}],
               retry: false
             ).status == 200

      # Wrong Content-Type -> 415; malformed JSON -> 400; unknown route -> 404
      assert Req.post!("#{url}/v1/fs/resolve_path",
               headers: [{"content-type", "text/plain"} | auth],
               body: ~s({"path":"a"}),
               retry: false
             ).status == 415

      assert Req.post!("#{url}/v1/fs/resolve_path",
               headers: [{"content-type", "application/json"} | auth],
               body: "{broken",
               retry: false
             ).status == 400

      assert Req.get!("#{url}/v1/unknown", headers: auth, retry: false).status == 404

      # Invalid payloads / malformed fence types -> 422
      for {path, payload} <- [
            {"/v1/fs/resolve_path", %{"path" => 123}},
            {"/v1/fs/write_file", %{"path" => "a.txt", "content_b64" => "!!!not_base64!!!"}},
            {"/v1/fs/write_file", %{"path" => "a.txt"}},
            {"/v1/exec/renew",
             %{
               "fence" => %{
                 "session_id" => "s",
                 "incarnation" => "bad",
                 "task_id" => 1,
                 "attempt_id" => 1
               },
               "lease_ms" => 1000
             }},
            {"/v1/exec/stream", %{"command" => %{"type" => "argv", "argv" => []}}}
          ] do
        assert Req.post!("#{url}#{path}", headers: auth, json: payload, retry: false).status ==
                 422
      end

      # Auto-fence (POST /v1/exec/stream without "fence") encodes cleanly in GET /v1/exec/fences!
      parent = self()

      stream_task =
        Task.async(fn ->
          Req.post!("#{url}/v1/exec/stream",
            headers: auth,
            json: %{"command" => %{"type" => "shell", "command" => "echo ready; sleep 0.15"}},
            into: fn {:data, chunk}, acc ->
              if chunk =~ "output", do: send(parent, :auto_stream_started)
              {:cont, acc}
            end,
            retry: false
          )
        end)

      assert_receive :auto_stream_started, 2_000
      fences_resp = Req.get!("#{url}/v1/exec/fences", headers: auth, retry: false)
      assert fences_resp.status == 200
      assert is_list(fences_resp.body["fences"])
      _ = Task.await(stream_task, 3_000)
    end

    test "Client handles malformed server JSON, invalid base64, and invalid NDJSON frames without crashing" do
      token = "mock-token"

      stub_plug = fn conn, _opts ->
        conn = Plug.Conn.put_resp_content_type(conn, "application/json")

        case conn.request_path do
          "/v1/fs/bind_cwd" ->
            Plug.Conn.send_resp(conn, 200, ~s({"unexpected":1}))

          "/v1/fs/read_lines" ->
            Plug.Conn.send_resp(conn, 200, ~s({"unexpected":1}))

          "/v1/fs/read_bytes" ->
            Plug.Conn.send_resp(conn, 200, ~s({"content_b64":"***bad***"}))

          "/v1/fs/list_dir" ->
            Plug.Conn.send_resp(conn, 200, ~s({"entries":["not_a_map"]}))

          "/v1/exec/stream" ->
            conn = Plug.Conn.send_chunked(conn, 200)

            {:ok, conn} =
              Plug.Conn.chunk(
                conn,
                ~s({"type":"result","result":{"exit_code":0,"output_b64":"***bad***"}}\n)
              )

            conn
        end
      end

      listener =
        start_supervised!(
          {Bandit, plug: stub_plug, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: :malformed_wire_bandit
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
      client = RemoteAgent.Client.new("http://127.0.0.1:#{port}", token: token)

      assert {:error, :invalid_response} = RemoteAgent.bind_cwd(client, "/tmp")
      assert {:error, :invalid_response} = RemoteAgent.read_file_lines(client, "a.txt")
      assert {:error, :invalid_base64} = RemoteAgent.read_file_bytes(client, "a.txt")
      assert {:error, :invalid_response} = RemoteAgent.list_dir(client, ".")
      assert {:error, :invalid_base64} = RemoteAgent.exec(client, {:shell, "echo hi"})
      assert {:error, :invalid_command} = RemoteAgent.exec(client, {:argv, []})
    end
  end

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition was not met before timeout")
      else
        Process.sleep(15)
        do_wait_until(fun, deadline)
      end
    end
  end
end
