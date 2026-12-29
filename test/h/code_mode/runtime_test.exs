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

  test "32 callbacks run together and replies preserve IDs in reverse completion order", ctx do
    script =
      runner("""
      read request
      #{call_frames(32)}
      replies=""
      separator=""
      i=0
      while [ "$i" -lt 32 ]; do
        read reply || exit 1
        replies="$replies$separator$reply"
        separator=","
        i=$((i + 1))
      done
      printf '{"ok":true,"value":[%s]}\\n' "$replies"
      """)

    {outer, ref} = start_blocked_runtime(ctx.admission, script)
    children = collect_callbacks(32)
    assert map_size(children) == 32
    assert Enum.all?(children, fn {_, pid} -> Process.alive?(pid) end)

    for id <- 32..1//-1 do
      pid = children[id]
      monitor = Process.monitor(pid)
      send(pid, :finish)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
    end

    assert_receive {:runtime_result, ^outer, {:ok, replies}}, 5000
    assert Enum.map(replies, & &1["call"]) == Enum.to_list(32..1//-1)
    assert Enum.all?(replies, &(&1["value"] == &1["call"]))
    assert_receive {:DOWN, ^ref, :process, ^outer, :normal}
    assert {:ok, _} = Admission.acquire(ctx.admission)
  end

  test "the 33rd concurrent call fails closed and awaits all existing callbacks", ctx do
    script = runner("read request\n" <> call_frames(33) <> "read reply\n")
    owner = self()

    assert {:error, "call_limit", _} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               admission: ctx.admission,
               executable: script,
               call_start: fn pid ->
                 send(owner, {:registered, pid})
                 :ok
               end,
               call: fn _, _ -> receive do: (:never -> {:ok, nil}) end
             )

    children =
      for _ <- 1..32 do
        assert_received {:registered, pid}
        refute Process.alive?(pid)
        pid
      end

    assert length(Enum.uniq(children)) == 32
    refute_received {:registered, _}
  end

  test "all 256 sequential callbacks are allowed but the 257th is never dispatched", ctx do
    calls =
      Enum.map_join(1..257, "\n", fn id -> call_frames(id..id) <> "read reply || exit 0\n" end)

    script = runner("read request\n" <> calls)
    owner = self()

    assert {:error, "call_limit", _} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               admission: ctx.admission,
               executable: script,
               call: fn _, %{"id" => id} ->
                 send(owner, {:effect, id})
                 {:ok, id}
               end
             )

    for id <- 1..256, do: assert_received({:effect, ^id})
    refute_received {:effect, _}
  end

  test "cooperative outer cancellation kills and awaits all callbacks even when they trap exits",
       ctx do
    script = runner("read request\n" <> call_frames(32) <> "read reply\n")
    {outer, ref} = start_blocked_runtime(ctx.admission, script)
    children = collect_callbacks(32)
    Process.exit(outer, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^outer, :shutdown}, 5000
    refute_received {:runtime_result, ^outer, _}
    Enum.each(children, fn {_, pid} -> refute Process.alive?(pid) end)
  end

  test "supervised cancellation returns only after every callback has exited", ctx do
    supervisor = start_supervised!({Task.Supervisor, name: nil})
    script = runner("read request\n" <> call_frames(32) <> "read reply\n")
    owner = self()
    admission = ctx.admission

    {:ok, outer} =
      Task.Supervisor.start_child(supervisor, fn ->
        Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
          admission: admission,
          executable: script,
          call: fn _, %{"id" => id} ->
            Process.flag(:trap_exit, true)
            send(owner, {:callback, id, self()})
            receive do: (:never -> {:ok, nil})
          end
        )
      end)

    children = collect_callbacks(32)
    assert :ok = Task.Supervisor.terminate_child(supervisor, outer)
    refute Process.alive?(outer)
    Enum.each(children, fn {_, pid} -> refute Process.alive?(pid) end)
  end

  test "rejected registration never dispatches and reaps the proposed callback", ctx do
    script =
      runner("""
      read request
      #{call_frames(1)}
      read reply
      printf '{"ok":true,"value":%s}\\n' "$reply"
      """)

    owner = self()

    assert {:ok, %{"call" => 1, "ok" => false, "error" => %{"code" => "denied"}}} =
             Runtime.run(request("unused", %{"capabilities" => ["fs.read"]}),
               admission: ctx.admission,
               executable: script,
               call_start: fn pid ->
                 send(owner, {:proposed, pid})
                 {:error, "denied", "Not authorized"}
               end,
               call: fn _, _ ->
                 send(owner, :unauthorized_effect)
                 {:ok, nil}
               end
             )

    assert_received {:proposed, pid}
    refute Process.alive?(pid)
    refute_received :unauthorized_effect
  end

  test "an independently killed callback is a catchable result, not an outer crash", ctx do
    script =
      runner("""
      read request
      #{call_frames(2)}
      read first
      read second
      printf '{"ok":true,"value":[%s,%s]}\\n' "$first" "$second"
      """)

    {outer, ref} = start_blocked_runtime(ctx.admission, script)
    children = collect_callbacks(2)
    monitor = Process.monitor(children[2])
    Process.exit(children[2], :kill)
    assert_receive {:DOWN, ^monitor, :process, _, :killed}
    send(children[1], :finish)
    assert_receive {:runtime_result, ^outer, {:ok, replies}}, 5000
    assert Enum.find(replies, &(&1["call"] == 2))["error"]["code"] == "tool_interrupted"
    assert Enum.find(replies, &(&1["call"] == 1))["value"] == 1
    assert_receive {:DOWN, ^ref, :process, ^outer, :normal}
  end

  test "deadline kills and awaits all 32 callbacks", ctx do
    script = runner("read request\n" <> call_frames(32) <> "read reply\n")
    {outer, ref} = start_blocked_runtime(ctx.admission, script, timeout_ms: 1500)
    children = collect_callbacks(32)
    assert_receive {:runtime_result, ^outer, {:error, "runtime_timeout", _}}, 5000
    Enum.each(children, fn {_, pid} -> refute Process.alive?(pid) end)
    assert_receive {:DOWN, ^ref, :process, ^outer, :normal}
  end

  for {name, ending, expected} <- [
        {"early success", "echo '{\"ok\":true,\"value\":42}'\n",
         {:error, "invalid_response", :message}},
        {"early error",
         "echo '{\"ok\":false,\"error\":{\"code\":\"javascript_error\",\"message\":\"root failure\"}}'\n",
         {:error, "javascript_error", "root failure"}},
        {"native exit", "exit 0\n", {:error, "runtime_failed", :message}},
        {"invalid final", "echo 'invalid-json'\n", {:error, "invalid_response", :message}}
      ] do
    test "#{name} cannot leave any of 32 callbacks alive", ctx do
      script = runner("read request\n" <> call_frames(32) <> "read reply\n" <> unquote(ending))
      {outer, ref} = start_blocked_runtime(ctx.admission, script)
      children = collect_callbacks(32)
      send(children[1], :finish)
      assert_receive {:runtime_result, ^outer, result}, 5000

      case unquote(Macro.escape(expected)) do
        {:error, code, :message} -> assert {:error, ^code, _} = result
        expected -> assert result == expected
      end

      Enum.each(children, fn {_, pid} -> refute Process.alive?(pid) end)
      assert_receive {:DOWN, ^ref, :process, ^outer, :normal}
    end
  end

  defp call_frames(count) when is_integer(count), do: call_frames(1..count)

  defp call_frames(ids) do
    Enum.map_join(ids, "", fn id ->
      "echo '{\"call\":#{id},\"function\":\"fs.read\",\"arguments\":{\"id\":#{id}}}'\n"
    end)
  end

  defp start_blocked_runtime(admission, script, opts \\ []) do
    owner = self()

    spawn_monitor(fn ->
      result =
        Runtime.run(
          request("unused", %{"capabilities" => ["fs.read"]}),
          [
            admission: admission,
            executable: script,
            call: fn _, %{"id" => id} ->
              Process.flag(:trap_exit, true)
              send(owner, {:callback, id, self()})
              receive do: (:finish -> {:ok, id})
            end
          ] ++ opts
        )

      send(owner, {:runtime_result, self(), result})
    end)
  end

  defp collect_callbacks(count) do
    Map.new(1..count, fn _ ->
      assert_receive {:callback, id, pid}, 5000
      {id, pid}
    end)
  end

  defp runner(body) do
    path = Path.join(System.tmp_dir!(), "h-live-runner-#{System.unique_integer([:positive])}")
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o700)
    on_exit(fn -> File.rm(path) end)
    path
  end

  if System.get_env("H_CODE_MODE_RUNNER") do
    test "real runner Promise.all permits 32 simultaneous callbacks and out-of-order completion",
         ctx do
      source = """
      return await Promise.all(Array.from({length: 32}, (_, i) => tools.fs.read({id: i + 1})));
      """

      owner = self()
      admission = ctx.admission

      {outer, ref} =
        spawn_monitor(fn ->
          result =
            Runtime.run(request(source, %{"capabilities" => ["fs.read"]}),
              admission: admission,
              call: fn "fs.read", %{"id" => id} ->
                send(owner, {:callback, id, self()})
                receive do: (:finish -> {:ok, id})
              end
            )

          send(owner, {:runtime_result, self(), result})
        end)

      children = collect_callbacks(32)

      for id <- 32..1//-1 do
        pid = children[id]
        monitor = Process.monitor(pid)
        send(pid, :finish)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
      end

      expected = Enum.to_list(1..32)
      assert_receive {:runtime_result, ^outer, {:ok, ^expected}}, 5000
      assert_receive {:DOWN, ^ref, :process, ^outer, :normal}
      assert {:ok, _} = Admission.acquire(admission)
    end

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
