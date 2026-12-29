defmodule H.CodeMode.VmRestartTest do
  use ExUnit.Case, async: true

  alias H.{Catalog, Daemon, Storage, StoreLock, WorkspaceLease}
  alias H.Provider.Fake

  @tag timeout: 30_000
  test "SIGKILL interrupts the sole outer invocation without replaying live inner effects" do
    id = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "h-code-live-vm-#{id}")
    data_dir = Path.join(root, "data")
    cwd = Path.join(root, "work")
    File.mkdir_p!(cwd)

    on_exit(fn ->
      File.rm(StoreLock.socket_path(data_dir))
      File.rm_rf!(root)
    end)

    calls = [
      op("test.vm_write", %{"path" => "counter", "content" => "tick"}),
      op("test.vm_write", %{"path" => "never", "content" => "bad"})
    ]

    port = start_vm(data_dir, cwd, calls)
    {:os_pid, spawned_pid} = Port.info(port, :os_pid)

    try do
      assert await_ready(port) == Integer.to_string(spawned_pid)
      assert {:error, :store_locked} = StoreLock.start_link(data_dir: data_dir)
      assert File.read!(Path.join(cwd, "counter")) == "tick"
      refute File.exists?(Path.join(cwd, "never"))
      {_, 0} = System.cmd("kill", ["-9", Integer.to_string(spawned_pid)])
      assert_receive {^port, {:exit_status, status}}, 5000
      assert status != 0
      assert Port.info(port) == nil

      {boot, entries} = persisted(data_dir, "unsafe")
      [outer] = Enum.filter(Map.values(boot.tasks), &(&1.kind == "tool_call"))
      assert outer.status == "running"
      assert outer.checkpoint["name"] == "code"
      assert outer.checkpoint["replay"] == "unsafe"
      refute Map.has_key?(outer.checkpoint, "code_plan")
      refute Map.has_key?(outer.checkpoint, "code_results")
      assert Enum.map(entries, & &1.kind) == ["user", "assistant"]

      {opts, fake} = recovery_stack(data_dir, id)
      Registry.register(H.CodeMode.VmTestObservers, "unsafe", nil)
      assert :ok = Daemon.recover_active_sessions(opts)
      [{server, _}] = Registry.lookup(opts[:registry], {:session, "unsafe"})
      await_terminal(server)
      [request] = Fake.requests(fake)
      [result] = Enum.filter(request.messages, &(&1.role == "tool"))
      assert result.name == "code"
      assert result.is_error
      assert inspect(result.content) =~ "interrupted"
      {recovered, entries} = persisted(data_dir, "unsafe")
      [done] = Enum.filter(Map.values(recovered.tasks), &(&1.kind == "tool_call"))
      assert done.id == outer.id
      assert done.status == "terminal"
      assert done.outcome["diagnostic"] == "interrupted"
      assert Enum.map(entries, & &1.kind) == ["user", "assistant", "tool_result", "assistant"]
      assert File.read!(Path.join(cwd, "counter")) == "tick"
      refute File.exists?(Path.join(cwd, "never"))
      refute_received {:effect_written, _, _, _}

      assert :ok =
               H.Session.Supervisor.stop_session(opts[:registry], opts[:runtime_sup], "unsafe")

      assert {:ok, detail} = Daemon.get_session_detail("unsafe", opts)
      assert Enum.all?(detail.tasks, &(&1.status == "terminal"))
      {_, reopened_entries} = persisted(data_dir, "unsafe")
      assert reopened_entries == entries
      assert length(Fake.requests(fake)) == 1
    after
      stop_vm(port, spawned_pid)
    end
  end

  defp recovery_stack(data_dir, id) do
    registry = :"H.CodeVm.Registry.#{id}"
    pubsub = :"H.CodeVm.PubSub.#{id}"
    catalog = :"H.CodeVm.Catalog.#{id}"
    table = :"h_code_vm_catalog_#{id}"
    lease = :"H.CodeVm.Lease.#{id}"
    runtime = :"H.CodeVm.Runtime.#{id}"
    start_supervised!({StoreLock, data_dir: data_dir})
    start_supervised!({Registry, keys: :unique, name: registry})
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    start_supervised!({Registry, keys: :unique, name: H.CodeMode.VmTestObservers})
    start_supervised!({Catalog, data_dir: data_dir, name: catalog, table: table})
    start_supervised!({WorkspaceLease, name: lease})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: runtime})

    fake =
      start_supervised!(
        {Fake,
         script: [
           {:reply, [], %{content: [%{type: "text", text: "Recovered unsafe invocation"}]}}
         ]}
      )

    opts = [
      registry: registry,
      pubsub: pubsub,
      catalog: catalog,
      catalog_table: table,
      workspace_lease: lease,
      runtime_sup: runtime,
      data_dir: data_dir,
      provider: Fake,
      provider_config: %{server: fake},
      storage_mod: H.Storage.File,
      storage_opts: [sync: :datasync],
      default_model: "fake:coder",
      tools: [H.Test.CodeModeTool, H.Test.CodeModeVmWrite, H.Tools.WaitSignal]
    ]

    {opts, fake}
  end

  defp start_vm(data_dir, cwd, calls) do
    script = """
    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:crypto)
    data_dir = System.fetch_env!("H_TEST_DATA_DIR")
    cwd = System.fetch_env!("H_TEST_CWD")
    children = [
      {H.StoreLock, data_dir: data_dir},
      Supervisor.child_spec({Registry, keys: :unique, name: H.Registry}, id: :registry),
      Supervisor.child_spec({Registry, keys: :duplicate, name: H.PubSub}, id: :pubsub),
      Supervisor.child_spec({Registry, keys: :unique, name: H.CodeMode.VmTestObservers}, id: :observers),
      {H.Catalog, data_dir: data_dir, name: H.Catalog, table: :h_catalog},
      {H.WorkspaceLease, name: H.WorkspaceLease},
      {DynamicSupervisor, strategy: :one_for_one, name: H.Session.RuntimeSupervisor},
      {H.Provider.Fake, name: H.CodeVm.Fake, script: []}
    ]
    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
    opts = [
      data_dir: data_dir, provider: H.Provider.Fake,
      provider_config: %{server: H.CodeVm.Fake}, storage_mod: H.Storage.File,
      storage_opts: [sync: :datasync], default_model: "fake:coder",
      tools: [H.Test.CodeModeTool, H.Test.CodeModeVmWrite, H.Tools.WaitSignal]
    ]

    sid = "unsafe"
    Registry.register(H.CodeMode.VmTestObservers, sid, nil)
    :ok = H.Provider.Fake.push_step(H.CodeVm.Fake, {:reply, [], %{
      content: [], finish_reason: "tool_calls", tool_calls: [
        %{id: "outer-unsafe", name: "code", arguments: %{"source" => "live", "input" => #{inspect(calls, limit: :infinity)}}}
      ]
    }})
    {:ok, _} = H.Daemon.create_session(%{
      "session_id" => sid, "cwd" => cwd, "agent" => %{"instructions" => "fixture"}
    }, opts)
    {:ok, _} = H.Daemon.execute_command(sid, %{
      "version" => 1, "request_id" => "run", "command" => "submit", "conversation_id" => "1",
      "args" => %{"type" => "input", "content" => "execute live code"}
    }, opts)
    receive do
      {:effect_written, "unsafe", "counter", worker} -> true = Process.alive?(worker)
    after
      5_000 -> raise "unsafe effect never reached its result gate"
    end
    [{server, _}] = Registry.lookup(H.Registry, {:session, sid})
    state = :sys.get_state(server)
    1 = map_size(state.workers)
    1 = Enum.count(state.tasks, fn {_, task} -> task.kind == "tool_call" end)
    1 = length(H.Provider.Fake.requests(H.CodeVm.Fake))
    IO.puts("READY:" <> System.pid())
    receive do
      :never -> :ok
    end
    """

    executable = System.find_executable("elixir")
    assert is_binary(executable)

    paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.filter(&File.dir?/1)
      |> Enum.flat_map(&["-pa", &1])

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:line, 4096},
      {:args, ["--erl", "+S 2:2"] ++ paths ++ ["-e", script]},
      {:env,
       [
         {~c"H_TEST_DATA_DIR", String.to_charlist(data_dir)},
         {~c"H_TEST_CWD", String.to_charlist(cwd)}
       ]}
    ])
  end

  defp await_ready(port) do
    await_ready(port, System.monotonic_time(:millisecond) + 10_000, [])
  end

  defp await_ready(port, deadline, output) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, {:eol, "READY:" <> pid}}} ->
        pid

      {^port, {:data, {_, line}}} ->
        await_ready(port, deadline, [line | output])

      {^port, {:exit_status, status}} ->
        flunk("child exited #{status}: #{inspect(Enum.reverse(output))}")
    after
      remaining -> flunk("child never reached READY: #{inspect(Enum.reverse(output))}")
    end
  end

  defp stop_vm(port, pid) do
    if Port.info(port) != nil do
      System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        5_000 -> if Port.info(port) != nil, do: Port.close(port)
      end
    end
  end

  defp persisted(data_dir, sid) do
    {:ok, store} = H.Storage.File.open_read_only(dir: Path.join([data_dir, "sessions", sid]))
    {:ok, boot, store} = Storage.read_bootstrap(store)
    {:ok, entries, store} = Storage.list_entries(store)
    :ok = Storage.close(store)
    {boot, entries}
  end

  defp await_terminal(server) do
    await_terminal(server, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_terminal(server, deadline) do
    state = :sys.get_state(server)

    cond do
      Enum.all?(state.tasks, fn {_, task} -> task.status == "terminal" end) and
          state.workers == %{} ->
        assert state.held_leases == %{}
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("session did not settle: #{inspect(state.tasks)}")

      true ->
        await_terminal(server, deadline)
    end
  end

  defp op(function, arguments), do: %{"function" => function, "arguments" => arguments}
end
