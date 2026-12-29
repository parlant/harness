defmodule H.RemoteAgent.Workers do
  @moduledoc false

  alias H.Credentials.Redacted
  alias H.ExecutionEnv

  def scoped_env(base_env, opts) do
    case Keyword.pop(opts, :cwd) do
      {nil, op_opts} ->
        {:ok, base_env, op_opts}

      {custom_cwd, op_opts} when is_binary(custom_cwd) ->
        if String.contains?(custom_cwd, <<0>>) or not String.starts_with?(custom_cwd, "/") do
          {:error, :einval}
        else
          with {:ok, canonical_cwd} <- canonicalize_remote_cwd(base_env, custom_cwd),
               {:ok, target_env} <- replace_env_cwd(base_env, canonical_cwd) do
            {:ok, target_env, op_opts}
          end
        end

      {_other, _op_opts} ->
        {:error, :einval}
    end
  end

  @doc false
  def run_exec_worker(%Redacted{value: spec}), do: run_exec_worker(spec)

  def run_exec_worker(%{
        agent_pid: agent_pid,
        caller_pid: caller_pid,
        op_ref: op_ref,
        fence: fence,
        target_env: target_env,
        command: command,
        host_opts: host_opts
      }) do
    Process.flag(:sensitive, true)

    opts =
      Keyword.put(host_opts, :on_output, fn chunk ->
        send(caller_pid, {:remote_exec_output, op_ref, chunk})
      end)

    result = ExecutionEnv.exec(target_env, command, opts)
    send(agent_pid, {:remote_worker_done, op_ref, fence, result})
  end

  @doc false
  def run_fs_worker(agent_pid, op_ref, base_env, %Redacted{value: fs_op}),
    do: run_fs_worker(agent_pid, op_ref, base_env, fs_op)

  def run_fs_worker(agent_pid, op_ref, base_env, fs_op) do
    Process.flag(:sensitive, true)
    reply = execute_fs_op(base_env, fs_op)
    send(agent_pid, {:remote_fs_done, op_ref, reply})
  end

  def resolve_task_supervisor(task_sup) when is_pid(task_sup), do: {task_sup, false}

  def resolve_task_supervisor(task_sup) when is_atom(task_sup) and not is_nil(task_sup) do
    if Process.whereis(task_sup) != nil do
      {task_sup, false}
    else
      {:ok, pid} = Task.Supervisor.start_link()
      {pid, true}
    end
  end

  def resolve_task_supervisor(_other) do
    {:ok, pid} = Task.Supervisor.start_link()
    {pid, true}
  end

  def wait_worker_down(worker_pid, worker_mon, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:DOWN, ^worker_mon, :process, ^worker_pid, _reason} ->
        :ok
    after
      remaining ->
        Process.exit(worker_pid, :kill)
        Process.demonitor(worker_mon, [:flush])
        :ok
    end
  end

  defp execute_fs_op(base_env, {:resolve_path, path, opts}) do
    with {:ok, target_env, _op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.resolve_path(target_env, path)
    end
  end

  defp execute_fs_op(base_env, {:canonical_path, path, opts}) do
    with {:ok, target_env, _op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.canonical_path(target_env, path)
    end
  end

  defp execute_fs_op(base_env, {:bind_cwd, path, opts}) do
    with {:ok, target_env, _op_opts} <- scoped_env(base_env, opts),
         {:ok, bound_env} <- ExecutionEnv.bind_cwd(target_env, path) do
      {:ok, ExecutionEnv.cwd(bound_env)}
    end
  end

  defp execute_fs_op(base_env, {:read_file_lines, path, opts}) do
    with {:ok, target_env, op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.read_file_lines(target_env, path, op_opts)
    end
  end

  defp execute_fs_op(base_env, {:read_file_bytes, path, opts}) do
    with {:ok, target_env, op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.read_file_bytes(target_env, path, op_opts)
    end
  end

  defp execute_fs_op(base_env, {:read_file_range, path, opts}) do
    with {:ok, target_env, op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.read_file_range(target_env, path, op_opts)
    end
  end

  defp execute_fs_op(base_env, {:write_file, path, content, opts}) do
    with {:ok, target_env, _op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.write_file(target_env, path, content)
    end
  end

  defp execute_fs_op(base_env, {:list_dir, path, opts}) do
    with {:ok, target_env, op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.list_dir(target_env, path, op_opts)
    end
  end

  defp execute_fs_op(base_env, {:list_files, path, opts}) do
    with {:ok, target_env, op_opts} <- scoped_env(base_env, opts) do
      ExecutionEnv.list_files(target_env, path, op_opts)
    end
  end

  defp canonicalize_remote_cwd({mod, env_state} = base_env, custom_cwd) do
    if is_map(env_state) and Map.has_key?(env_state, :cwd) do
      ExecutionEnv.resolve_path({mod, %{env_state | cwd: "/"}}, custom_cwd)
    else
      ExecutionEnv.resolve_path(base_env, custom_cwd)
    end
  end

  defp replace_env_cwd({mod, env_state} = base_env, canonical_cwd) do
    if is_map(env_state) and Map.has_key?(env_state, :cwd) do
      {:ok, {mod, %{env_state | cwd: canonical_cwd}}}
    else
      ExecutionEnv.bind_cwd(base_env, canonical_cwd)
    end
  end
end
