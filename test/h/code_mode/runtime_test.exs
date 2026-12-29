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
        "version" => 1,
        "source" => source,
        "input" => nil,
        "results" => [],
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
    # Exercise the watchdog-expiry transition without waiting fifteen seconds.
    send(admission, {:expired, token})
    assert {:ok, _} = Admission.acquire(admission)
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
    test "real WASM Port supports pure transforms, descriptors and bounded failures", %{
      admission: admission
    } do
      opts = [admission: admission]

      assert {:ok, [4, 6]} =
               Runtime.run(request("return input.map(x => x * 2);", %{"input" => [2, 3]}), opts)

      assert {:ok, %{"type" => "h.code.plan", "operations" => [%{"function" => "fs.read"}]}} =
               Runtime.run(
                 request("return h.plan([h.fs.read({path: 'README.md'})]);", %{
                   "capabilities" => ["fs.read"]
                 }),
                 opts
               )

      assert {:ok, 2} =
               Runtime.run(request("return results.length;", %{"results" => [%{}, %{}]}), opts)

      assert {:error, "javascript_error", _} = Runtime.run(request("return process.env;"), opts)

      assert {:error, "invalid_result", _} =
               Runtime.run(request("return {bad: undefined};"), opts)

      assert {:error, "guest_limit", _} = Runtime.run(request("while (true) {}"), opts)
      assert {:ok, _} = Admission.acquire(admission)
    end
  end
end
