defmodule HSetup.Installer.Service do
  @moduledoc false

  @max_cmd_output_bytes 262_144

  @spec maybe_setup(
          :skip_service | :install_service,
          String.t(),
          String.t(),
          String.t(),
          (String.t() -> any())
        ) :: :ok | {:error, term()}
  def maybe_setup(:skip_service, _os, _current_link, _data_dir, _log), do: :ok

  def maybe_setup(:install_service, "darwin", current_link, data_dir, log) do
    with :ok <- File.mkdir_p(data_dir),
         :ok <- File.chmod(data_dir, 0o700) do
      hi = Path.join(current_link, "bin/hi")
      launcher = Path.join(current_link, "bin/h-daemon")

      args =
        case run_cmd_bounded(
               hi,
               ["daemon", "check-service", "--data-dir", data_dir],
               [{"H_DATA_DIR", data_dir}]
             ) do
          {:ok, _, 0} -> ["daemon", "restart-service"]
          _ -> ["daemon", "install-service", "--launcher", launcher]
        end

      case run_cmd_bounded(hi, args, [{"H_DATA_DIR", data_dir}]) do
        {:ok, out, 0} ->
          if String.trim(out) != "", do: log.(String.trim(out))
          :ok

        {:ok, out, code} ->
          {:error, "hi #{Enum.join(args, " ")} exited #{code}: #{String.trim(out)}"}

        {:error, :timeout} ->
          {:error, "hi #{Enum.join(args, " ")} timed out"}

        {:error, {:spawn_failed, reason}} ->
          {:error, "hi #{Enum.join(args, " ")} failed to start (#{inspect(reason)})"}
      end
    end
  end

  def maybe_setup(:install_service, "linux", current_link, data_dir, log) do
    xdg = System.get_env("XDG_CONFIG_HOME") || Path.join(System.user_home!(), ".config")
    unit_dir = Path.join(xdg, "systemd/user")
    unit_path = Path.join(unit_dir, "harness-daemon.service")
    launcher = Path.join(current_link, "bin/h-daemon")

    with :ok <- validate_systemd_path(launcher),
         :ok <- validate_systemd_path(data_dir),
         :ok <- File.mkdir_p(data_dir),
         :ok <- File.chmod(data_dir, 0o700),
         :ok <- File.mkdir_p(unit_dir),
         :ok <- File.write(unit_path, systemd_unit_text(launcher, data_dir)),
         :ok <- File.chmod(unit_path, 0o600),
         :ok <- run_systemctl(["--user", "daemon-reload"]),
         :ok <- run_systemctl(["--user", "enable", "harness-daemon.service"]),
         :ok <- run_systemctl(["--user", "restart", "harness-daemon.service"]) do
      log.("Installed systemd user service: #{unit_path}")
      :ok
    end
  end

  @spec run_cmd_bounded(
          String.t(),
          [String.t()],
          [{String.t(), String.t()}],
          pos_integer()
        ) :: {:ok, String.t(), non_neg_integer()} | {:error, :timeout | {:spawn_failed, term()}}
  def run_cmd_bounded(exe, args, env, timeout_ms \\ 60_000) do
    env_opts =
      Enum.map(env, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    port =
      Port.open({:spawn_executable, exe}, [
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        args: args,
        env: env_opts
      ])

    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} -> pid
        _ -> nil
      end

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    try do
      case collect_cmd_port(port, [], 0, deadline) do
        {:error, :timeout} = err ->
          kill_cmd_os_pid(os_pid)
          err

        other ->
          other
      end
    after
      safe_close_cmd_port(port)
      flush_cmd_port_messages(port)
    end
  rescue
    e in ErlangError -> {:error, {:spawn_failed, e.original}}
    ArgumentError -> {:error, {:spawn_failed, :badarg}}
  end

  defp validate_systemd_path(path) do
    if String.contains?(path, ["\n", "\r", "\""]) do
      {:error, "service path contains unsupported characters: #{inspect(path)}"}
    else
      :ok
    end
  end

  defp systemd_unit_text(launcher, data_dir) do
    """
    [Unit]
    Description=Harness (H) Daemon
    After=network-online.target

    [Service]
    Type=simple
    ExecStart="#{launcher}" --data-dir "#{data_dir}"
    WorkingDirectory=#{data_dir}
    Restart=on-failure
    RestartSec=5
    TimeoutStopSec=660

    [Install]
    WantedBy=default.target
    """
  end

  defp run_systemctl(args) do
    case System.find_executable("systemctl") do
      nil ->
        {:error, "systemctl is required for --service on Linux"}

      exe ->
        case run_cmd_bounded(exe, args, []) do
          {:ok, _out, 0} ->
            :ok

          {:ok, out, code} ->
            {:error, "systemctl #{Enum.join(args, " ")} exited #{code}: #{String.trim(out)}"}

          {:error, :timeout} ->
            {:error, "systemctl #{Enum.join(args, " ")} timed out"}

          {:error, {:spawn_failed, reason}} ->
            {:error, "systemctl #{Enum.join(args, " ")} failed to start (#{inspect(reason)})"}
        end
    end
  end

  defp collect_cmd_port(port, acc, bytes, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, chunk}} ->
        if bytes < @max_cmd_output_bytes do
          take = min(byte_size(chunk), @max_cmd_output_bytes - bytes)
          part = binary_part(chunk, 0, take)
          collect_cmd_port(port, [part | acc], bytes + take, deadline)
        else
          collect_cmd_port(port, acc, bytes, deadline)
        end

      {^port, {:exit_status, status}} ->
        out =
          acc
          |> Enum.reverse()
          |> IO.iodata_to_binary()
          |> String.replace_invalid()

        {:ok, out, status}
    after
      remaining ->
        {:error, :timeout}
    end
  end

  defp safe_close_cmd_port(port) do
    if Port.info(port) != nil, do: Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  defp flush_cmd_port_messages(port) do
    receive do
      {^port, _} -> flush_cmd_port_messages(port)
    after
      0 -> :ok
    end
  end

  defp kill_cmd_os_pid(os_pid) when is_integer(os_pid) and os_pid > 0 do
    case System.find_executable("kill") do
      exe when is_binary(exe) ->
        _ = System.cmd(exe, ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
        :ok

      nil ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp kill_cmd_os_pid(_), do: :ok
end
