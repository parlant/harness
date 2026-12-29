defmodule H.DaemonMaintenanceTest do
  use ExUnit.Case, async: false

  alias H.{Daemon, StoreLock}
  alias H.Daemon.{Instance, Maintenance}
  alias H.Provider.Fake

  @tag :tmp_dir
  test "does not approve shutdown until accepted work finishes; fences later commands", %{
    tmp_dir: dir
  } do
    data = Path.join(dir, "store")
    cwd = Path.join(dir, "work")
    File.mkdir!(cwd)
    on_exit(fn -> File.rm(StoreLock.socket_path(data)) end)
    gate = make_ref()

    fake =
      start_supervised!(
        {Fake,
         script: [{:gate, [], self(), gate, %{content: [%{type: "text", text: "Finished"}]}}]}
      )

    start_supervised!(
      {Instance,
       data_dir: data,
       provider: Fake,
       provider_config: %{server: fake},
       default_model: "fake:coder",
       shutdown_owner: self()}
    )

    opts = Daemon.instance_options()
    assert {:ok, _} = Daemon.create_session(%{"session_id" => "idle-guard", "cwd" => cwd}, opts)
    assert {:ok, _} = Daemon.execute_command("idle-guard", submit("original"), opts)
    assert_receive {:gate_entered, ^gate, worker}, 2_000
    assert {:error, :daemon_busy} = Maintenance.stop_if_idle(opts)
    assert Process.alive?(worker)
    send(worker, {:release, gate})
    await_shutdown(opts, 100)

    assert {:error, :daemon_draining} =
             Daemon.execute_command("idle-guard", submit("later"), opts)

    assert {:error, :daemon_draining} = Daemon.create_session(%{"cwd" => cwd}, opts)
    assert {:ok, %{items: entries}} = Daemon.scan_entries("idle-guard", "1", %{}, opts)
    assert Enum.any?(entries, &(&1.kind == "assistant"))
    assert Fake.requests(fake) |> length() == 1
  end

  @tag :tmp_dir
  test "tracks overlapping token reservations independently and cleans up on caller crash", %{
    tmp_dir: dir
  } do
    data = Path.join(dir, "store")
    on_exit(fn -> File.rm(StoreLock.socket_path(data)) end)

    start_supervised!(
      {Instance,
       data_dir: data,
       provider: Fake,
       provider_config: %{},
       default_model: "fake:coder",
       shutdown_owner: self()}
    )

    opts = Daemon.instance_options()
    table = opts[:maintenance_table]

    # Two overlapping reservations from the same PID
    assert {:ok, tok_a} = H.Daemon.Boot.admit(table)
    assert {:ok, tok_b} = H.Daemon.Boot.admit(table)
    assert tok_a != tok_b

    # Releasing tok_a leaves tok_b active so drain cannot finish yet
    H.Daemon.Boot.release(tok_a)

    # Also test a separate caller process crashing while holding a reservation
    parent = self()

    holder =
      spawn(fn ->
        {:ok, tok_c} = H.Daemon.Boot.admit(table)
        send(parent, {:held, tok_c})

        receive do
          :never -> :ok
        end
      end)

    assert_receive {:held, _tok_c}

    assert {:ok, %{state: "draining"}} = Maintenance.drain_and_stop(opts)
    refute_receive :shutdown_drained, 30

    H.Daemon.Boot.release(tok_b)
    refute_receive :shutdown_drained, 30

    mon = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^mon, :process, ^holder, :killed}
    assert_receive :shutdown_drained, 1_000
  end

  @tag :tmp_dir
  test "rejects shutdown when unmanaged or when maintenance table / Boot is torn down", %{
    tmp_dir: dir
  } do
    assert {:error, :shutdown_not_supported} = Maintenance.stop_if_idle([])
    assert {:error, :shutdown_not_supported} = Maintenance.drain_and_stop([])
    assert H.Daemon.Boot.options() == nil
    assert {:error, :daemon_unavailable} = H.Daemon.Boot.extensions_status()

    # Deleted ETS reference returns :daemon_unavailable instead of ArgumentError
    dead_table = :ets.new(:dead_maint, [:set, :public])
    :ets.delete(dead_table)

    assert {:error, :daemon_unavailable} =
             Maintenance.stop_if_idle(maintenance_table: dead_table)

    assert {:error, :daemon_unavailable} =
             Maintenance.drain_and_stop(maintenance_table: dead_table)

    # Unmanaged instance (no shutdown_owner) returns :shutdown_not_supported
    data = Path.join(dir, "unmanaged")
    on_exit(fn -> File.rm(StoreLock.socket_path(data)) end)
    start_supervised!({Instance, data_dir: data, provider: Fake, default_model: "fake:coder"})
    opts = Daemon.instance_options()
    assert {:error, :shutdown_not_supported} = Maintenance.stop_if_idle(opts)
    assert {:error, :shutdown_not_supported} = Maintenance.drain_and_stop(opts)
  end

  @tag :tmp_dir
  test "H.Application.start_instance/1 -> stop_instance/0 -> start_instance/1 restarts cleanly",
       %{
         tmp_dir: dir
       } do
    start_supervised!(%{
      id: H.Supervisor,
      start: {Supervisor, :start_link, [[], [strategy: :one_for_one, name: H.Supervisor]]},
      type: :supervisor
    })

    data = Path.join(dir, "app-inst")
    on_exit(fn -> File.rm(StoreLock.socket_path(data)) end)

    assert :ok = H.Application.stop_instance()

    assert {:ok, pid1} =
             H.Application.start_instance(
               data_dir: data,
               api_socket: false,
               discover_models: false,
               no_extensions: true
             )

    assert is_pid(pid1) and Process.alive?(pid1)
    assert :ok = H.Application.stop_instance()
    refute Process.alive?(pid1)

    assert {:ok, pid2} =
             H.Application.start_instance(
               data_dir: data,
               api_socket: false,
               discover_models: false,
               no_extensions: true
             )

    assert is_pid(pid2) and pid2 != pid1
    assert :ok = H.Application.stop_instance()
  end

  defp submit(id) do
    %{
      "version" => 1,
      "request_id" => id,
      "command" => "submit",
      "conversation_id" => "1",
      "args" => %{"type" => "input", "content" => "Build candidate"}
    }
  end

  defp await_shutdown(opts, attempts) do
    case Maintenance.stop_if_idle(opts) do
      {:ok, %{state: "stopping"}} ->
        :ok

      {:error, :daemon_busy} when attempts > 0 ->
        Process.sleep(10)
        await_shutdown(opts, attempts - 1)

      other ->
        flunk("expected idle shutdown, got #{inspect(other)}")
    end
  end
end
