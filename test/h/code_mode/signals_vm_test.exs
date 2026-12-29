defmodule H.CodeMode.SignalsVmTest do
  use ExUnit.Case, async: true

  @tag timeout: 15_000
  test "SIGKILL and fresh BEAM preserve consumption without replaying code or restoring live waits" do
    root = Path.join("/private/tmp", "h-signals-vm-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "work"))
    on_exit(fn -> File.rm_rf!(root) end)

    port = start_vm(root, :consume)
    {:os_pid, pid} = Port.info(port, :os_pid)

    try do
      assert await_marker(port, "READY:") == Integer.to_string(pid)
      assert File.read!(Path.join(root, "work/evaluator-runs")) == "run\n"
      assert {_, 0} = System.cmd("kill", ["-9", Integer.to_string(pid)])
      assert_receive {^port, {:exit_status, status}}, 3000
      assert status != 0
      assert Port.info(port) == nil
    after
      stop_owned_vm(port, pid)
    end

    recovery = start_vm(root, :recover)
    {:os_pid, recovery_pid} = Port.info(recovery, :os_pid)

    try do
      assert await_marker(recovery, "RECOVERED:") == Integer.to_string(recovery_pid)
      assert_receive {^recovery, {:exit_status, 0}}, 3000
      assert Port.info(recovery) == nil
      assert File.read!(Path.join(root, "work/evaluator-runs")) == "run\n"
    after
      stop_owned_vm(recovery, recovery_pid)
    end
  end

  defp start_vm(root, mode) do
    executable = System.find_executable("elixir")
    assert is_binary(executable)
    paths = :code.get_path() |> Enum.map(&List.to_string/1) |> Enum.filter(&File.dir?/1)

    args =
      ["--erl", "+S 2:2"] ++
        Enum.flat_map(paths, &["-pa", &1]) ++
        ["-e", "H.Test.CodeModeSignalVm.run(#{inspect(mode)})"]

    Port.open({:spawn_executable, executable}, [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:line, 4096},
      {:args, args},
      {:env, [{~c"H_SIGNAL_VM_ROOT", String.to_charlist(root)}]}
    ])
  end

  defp await_marker(port, marker),
    do: await_marker(port, marker, System.monotonic_time(:millisecond) + 5000, [])

  defp await_marker(port, marker, deadline, output) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, {:eol, line}}} ->
        if String.starts_with?(line, marker),
          do: String.replace_prefix(line, marker, ""),
          else: await_marker(port, marker, deadline, [line | output])

      {^port, {:data, {_, line}}} ->
        await_marker(port, marker, deadline, [line | output])

      {^port, {:exit_status, status}} ->
        flunk("child BEAM exited #{status}: #{inspect(Enum.reverse(output))}")
    after
      remaining -> flunk("child BEAM did not reach #{marker}: #{inspect(Enum.reverse(output))}")
    end
  end

  defp stop_owned_vm(port, pid) do
    if Port.info(port) != nil do
      System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)

      receive do
        {^port, {:exit_status, _}} -> :ok
      after
        3000 -> if Port.info(port) != nil, do: Port.close(port)
      end
    end
  end
end
