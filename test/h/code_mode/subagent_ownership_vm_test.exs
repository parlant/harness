defmodule H.CodeMode.SubagentOwnershipVmTest do
  use ExUnit.Case, async: true

  @tag timeout: 20_000
  test "SIGKILL recovery cancels terminal outer ownership without creating or submitting work" do
    root = Path.join("/private/tmp", "h-owned-vm-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    common = """
    Application.ensure_all_started(:logger)
    Application.ensure_all_started(:crypto)
    root = System.fetch_env!("H_OWNED_VM_ROOT")
    {:ok, _} = H.StoreLock.start_link(data_dir: root)
    {:ok, _} = Registry.start_link(keys: :unique, name: H.Registry)
    {:ok, _} = Registry.start_link(keys: :duplicate, name: H.PubSub)
    {:ok, _} = H.Catalog.start_link(data_dir: root)
    {:ok, _} = H.WorkspaceLease.start_link([])
    {:ok, _} = DynamicSupervisor.start_link(strategy: :one_for_one, name: H.Session.RuntimeSupervisor)
    {:ok, fake} = H.Provider.Fake.start_link(script: [])
    opts = [data_dir: root, provider: H.Provider.Fake, provider_config: %{server: fake}, storage_opts: [sync: :sync], default_model: "fake:coder"]
    identity = %{"session_id" => "child", "conversation_id" => 1, "request_id" => "late-admission", "cleanup" => "pending"}
    """

    before_crash =
      common <>
        """
        {:ok, _} = H.Daemon.create_session(%{"session_id" => "parent", "cwd" => root, "agent" => %{"instructions" => "fixture"}}, opts)
        {:ok, _} = H.Daemon.create_session(%{"session_id" => "child", "cwd" => root, "parent" => %{"session_id" => "parent"}, "agent" => %{"instructions" => "fixture"}}, opts)
        [{parent, _}] = Registry.lookup(H.Registry, {:session, "parent"})
        :sys.replace_state(parent, fn state ->
          {:ok, id, store} = H.Storage.mint_id(state.store)
          task = H.Task.new(%{id: id, kind: "tool_call", owner: {:conversation, 1}, status: "terminal", checkpoint: %{"name" => "code", "conversation_id" => 1}, memos: %{"code_subagent_ownership" => [identity]}})
          {:ok, %{seqs: [seq]}, store} = H.Storage.commit(store, [[{:put_task, task}]])
          state = %{state | tasks: Map.put(state.tasks, id, task), store: store, seq: seq}
          H.Session.Server.State.report_catalog_active(state)
          # Stop cleanup before its first tick while still in the single writer.
          Process.cancel_timer(state.code_subagent_cleanup_timer)
          state
        end)
        :sys.suspend(parent)
        {:ok, %{active: true}} = H.Catalog.get_session("parent")
        IO.puts("OWNERSHIP_READY")
        receive do: (:never -> :ok)
        """

    port = launch(before_crash, root)
    {:os_pid, os_pid} = Port.info(port, :os_pid)
    on_exit(fn -> if Port.info(port), do: System.cmd("kill", ["-9", to_string(os_pid)]) end)
    assert :ready = await_line(port, "OWNERSHIP_READY")
    assert {_, 0} = System.cmd("kill", ["-9", to_string(os_pid)])
    assert_receive {^port, {:exit_status, _}}, 5000

    after_crash =
      common <>
        """
        :ok = H.Daemon.recover_active_sessions(opts)
        [{parent, _}] = Registry.lookup(H.Registry, {:session, "parent"})
        deadline = System.monotonic_time(:millisecond) + 5000
        wait = fn wait ->
          state = :sys.get_state(parent)
          if Enum.any?(state.tasks, fn {_, task} -> H.Session.CodeMode.LiveSubagents.pending?(task) end) do
            true = System.monotonic_time(:millisecond) < deadline
            wait.(wait)
          end
        end
        wait.(wait)
        {:ok, %{status: "withdrawn"}} = H.Daemon.get_submission("child", "late-admission", opts)
        [{child, _}] = Registry.lookup(H.Registry, {:session, "child"})
        {:error, {:conflict, _}} = H.Session.Server.code_subagent_target(child, {:submit, identity, "must not run", true})
        [] = H.Provider.Fake.requests(fake)
        2 = length(H.Catalog.list_sessions())
        IO.puts("OWNERSHIP_RECOVERED")
        """

    recovered = launch(after_crash, root)
    on_exit(fn -> if Port.info(recovered), do: Port.close(recovered) end)
    assert :ready = await_line(recovered, "OWNERSHIP_RECOVERED")
    assert_receive {^recovered, {:exit_status, 0}}, 5000
  end

  defp launch(script, root) do
    paths = :code.get_path() |> Enum.map(&List.to_string/1) |> Enum.filter(&File.dir?/1)
    args = Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]

    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:line, 8192},
      {:args, args},
      {:env, [{~c"H_OWNED_VM_ROOT", String.to_charlist(root)}, {~c"ERL_FLAGS", ~c"+S 2:2"}]}
    ])
  end

  defp await_line(port, expected, output \\ "") do
    receive do
      {^port, {:data, {:eol, ^expected}}} -> :ready
      {^port, {:data, {_, line}}} -> await_line(port, expected, output <> line <> "\n")
      {^port, {:exit_status, code}} -> flunk("VM exited #{code}: #{output}")
    after
      7000 -> flunk("VM did not report #{expected}: #{output}")
    end
  end
end
