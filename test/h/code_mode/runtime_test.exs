defmodule H.CodeMode.RuntimeTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.{Admission, Runtime}

  setup do
    admission = start_supervised!({Admission, name: nil, limit: 1})
    %{admission: admission}
  end

  defp request(source, extra \\ %{}) do
    Map.merge(
      %{
        "version" => 2,
        "source" => source,
        "input" => nil,
        "capabilities" => []
      },
      extra
    )
  end

  test "unavailable runner fails closed without admission", %{admission: admission} do
    assert {:error, "runtime_unavailable", _} =
             Runtime.run(request("return 1;"),
               executable: "/no/such/code-runner",
               admission: admission
             )

    assert {:ok, _} = Admission.acquire(admission)
  end

  test "admission is bounded, owner-fenced and retains abandoned slots", %{admission: admission} do
    assert {:ok, token} = Admission.acquire(admission)
    assert {:error, :busy} = Admission.acquire(admission)
    parent = self()

    pid =
      spawn(fn ->
        Admission.release(admission, token)
        send(parent, :released)
      end)

    monitor = Process.monitor(pid)
    assert_receive :released
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    assert {:error, :busy} = Admission.acquire(admission)
    Admission.abandon(admission, token)
    assert {:error, :busy} = Admission.acquire(admission)
    Admission.release(admission, token)
    assert {:ok, _} = Admission.acquire(admission)
  end

  test "worker death does not immediately reuse native capacity", %{admission: admission} do
    parent = self()
    pid = spawn(fn -> send(parent, {:acquired, Admission.acquire(admission)}) end)
    monitor = Process.monitor(pid)
    assert_receive {:acquired, {:ok, token}}
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}
    assert {:error, :busy} = Admission.acquire(admission)
    # Exercise watchdog expiry without waiting for its cleanup grace window.
    send(admission, {:expired, token})
    assert {:ok, _} = Admission.acquire(admission)
  end

  test "bridge rejects unauthorized calls without invoking the host", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.write","arguments":{"path":"x"}}'
      read reply
      echo '{"ok":true,"value":"done"}'
      """)

    assert {:ok, "done"} =
             Runtime.run(request("unused"),
               executable: runner,
               admission: admission,
               call: fn _, _ -> flunk("unauthorized dispatch") end
             )
  end

  test "duplicate call IDs fail closed after at most one effect", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      read reply
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      read reply
      """)

    owner = self()

    assert {:error, "call_limit", _} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               executable: runner,
               admission: admission,
               call: fn _, _ ->
                 send(owner, :effect)
                 {:ok, nil}
               end
             )

    assert_received :effect
    refute_received :effect
  end

  test "host exceptions are sanitized into catchable bridge errors", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      read reply
      case "$reply" in
        *NEVER_EXPOSE*) echo '{"ok":true,"value":"leaked"}' ;;
        *tool_failed*) echo '{"ok":true,"value":"sanitized"}' ;;
        *) echo '{"ok":true,"value":"wrong"}' ;;
      esac
      """)

    assert {:ok, "sanitized"} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               executable: runner,
               admission: admission,
               call: fn _, _ -> raise "NEVER_EXPOSE" end
             )
  end

  test "blocked callbacks are killed at the invocation deadline", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      read reply
      """)

    owner = self()
    started = System.monotonic_time(:millisecond)

    assert {:error, "runtime_timeout", _} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               executable: runner,
               admission: admission,
               timeout_ms: 1000,
               call: fn _, _ ->
                 send(owner, {:host_worker, self()})

                 receive do
                   :never -> {:ok, nil}
                 end
               end
             )

    assert System.monotonic_time(:millisecond) - started < 3000
    assert_received {:host_worker, worker}
    refute Process.alive?(worker)
  end

  test "native exit cancels a blocked host callback", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      exit 0
      """)

    owner = self()

    assert {:error, "runtime_failed", _} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               executable: runner,
               admission: admission,
               call_start: fn pid ->
                 send(owner, {:host_worker, pid})
                 :ok
               end,
               call: fn _, _ ->
                 receive do
                   :never -> {:ok, nil}
                 end
               end
             )

    assert_received {:host_worker, worker}
    refute Process.alive?(worker)
  end

  test "outer owner death terminates its linked host callback", %{admission: admission} do
    runner =
      runner("""
      read request
      echo '{"call":1,"function":"fs.read","arguments":{}}'
      read reply
      """)

    owner = self()

    outer =
      spawn(fn ->
        Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
          executable: runner,
          admission: admission,
          call: fn _, _ ->
            send(owner, {:host_worker, self()})

            receive do
              :never -> {:ok, nil}
            end
          end
        )
      end)

    assert_receive {:host_worker, worker}, 5000
    monitor = Process.monitor(worker)
    Process.exit(outer, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
  end

  defp runner(body) do
    path = Path.join(System.tmp_dir!(), "h-live-runner-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm(path) end)
    path
  end

  if System.get_env("H_CODE_MODE_RUNNER") do
    @tag timeout: 20_000
    test "killing a real Port owner closes the runner and retains admission", %{
      admission: admission
    } do
      worker = spawn(fn -> Runtime.run(request("while (true) {}"), admission: admission) end)
      monitor = Process.monitor(worker)
      port = await_port(worker, 1000)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 5000
      assert {:error, :busy} = Admission.acquire(admission)
      assert_native_exited(os_pid, 1000)
    end

    defp await_port(_worker, 0), do: flunk("runner Port did not open")

    defp await_port(worker, attempts) do
      {:links, links} = Process.info(worker, :links)

      case Enum.find(links, &is_port/1) do
        nil ->
          receive do
          after
            1 -> await_port(worker, attempts - 1)
          end

        port ->
          port
      end
    end

    defp assert_native_exited(_pid, 0), do: flunk("owned runner survived its watchdog")

    defp assert_native_exited(pid, attempts) do
      # Query only the OS process obtained from our Port; never kill a reused PID.
      case System.cmd("ps", ["-p", Integer.to_string(pid), "-o", "comm="]) do
        {_, 1} ->
          :ok

        {_, 0} ->
          receive do
          after
            10 -> assert_native_exited(pid, attempts - 1)
          end
      end
    end

    @tag timeout: 30_000
    test "real WASM Port supports pure transforms, live calls and bounded failures", %{
      admission: admission
    } do
      opts = [admission: admission]

      assert {:ok, [4, 6]} =
               Runtime.run(request("return input.map(x => x * 2);", %{"input" => [2, 3]}), opts)

      assert {:ok, "next.txt"} =
               Runtime.run(
                 request("const r = await tools.fs.read({path: 'manifest'}); return r.next;", %{
                   "capabilities" => ["fs.read"]
                 }),
                 Keyword.put(opts, :call, fn "fs.read", %{"path" => "manifest"} ->
                   {:ok, %{"next" => "next.txt"}}
                 end)
               )

      assert {:ok, "missing"} =
               Runtime.run(
                 request(
                   "try { await tools.fs.read({path: 'missing'}); } catch (e) { return e.code; }",
                   %{
                     "capabilities" => ["fs.read"]
                   }
                 ),
                 Keyword.put(opts, :call, fn _, _ -> {:error, "missing", "File missing"} end)
               )

      assert {:error, "javascript_error", _} = Runtime.run(request("return process.env;"), opts)

      assert {:error, "invalid_result", _} =
               Runtime.run(request("return {bad: undefined};"), opts)

      assert {:error, "guest_limit", _} = Runtime.run(request("while (true) {}"), opts)
      assert {:ok, _} = Admission.acquire(admission)
    end
  end
end
