defmodule H.Session.CodeMode.Live do
  @moduledoc false

  alias H.{ExecutionEnv, Tool, WorkspaceLease}
  alias H.CodeMode.{Catalogue, Result}
  alias H.Session.CodeMode
  alias H.Session.Server.Tools.Approval

  # The runtime invokes this closure synchronously in the outer tool worker.
  # Its identity is also checked by the coordinator: spawning a callback task
  # would escape the outer worker's cleanup lifetime and is not supported.
  def callback(fence, context) do
    fn function, args -> call(fence, context, function, args) end
  end

  def authorize(%{fence: fence} = request, pid, state) do
    with {:ok, task, worker} <- active_worker(fence, pid, state),
         :ok <- call_limit(request, worker),
         {:ok, dispatch} <- resolve(request, task, state),
         :ok <- unchanged(request, dispatch) do
      worker =
        if request.phase == :prepare,
          do: %{worker | code_mode_calls: worker.code_mode_calls + 1},
          else: worker

      state = put_in(state.workers[fence.attempt_id], worker)
      reply = if request.phase == :prepare, do: {:ok, dispatch}, else: :ok
      {reply, state}
    else
      {:error, _, _} = error -> {error, state}
    end
  end

  defp call(fence, context, function, args) do
    request = %{fence: fence, function: function, args: args, phase: :prepare}

    with {:ok, dispatch} <- authorize_call(request),
         {:ok, env} <- bind_cwd(dispatch),
         {:ok, lease} <- acquire_lease(dispatch, env) do
      try do
        request = Map.merge(request, %{phase: :execute, fingerprint: dispatch.fingerprint})

        with :ok <- authorize_call(request) do
          context =
            context
            |> Map.put(:env, env)
            |> Map.put(:code_mode_capabilities, dispatch.scope.capabilities)
            |> Map.put(:code_mode_tools, dispatch.scope.tools)
            |> Map.delete(:code_mode_call)

          execute(dispatch, context)
        end
      after
        release_lease(dispatch, lease)
      end
    end
  rescue
    _ -> {:error, "host_call_failed", "Host call failed; completed effects are not rolled back."}
  catch
    :exit, _ ->
      {:error, "interrupted", "Code invocation is no longer available. Submit new code."}
  end

  defp authorize_call(%{fence: %{server: server}} = request) do
    GenServer.call(server, {:code_mode_authorize, request})
  end

  defp active_worker(fence, pid, state) do
    task = state.tasks[fence.task_id]
    worker = state.workers[fence.attempt_id]

    if fence.incarnation == state.incarnation and
         match?(%{pid: ^pid, task_id: id} when id == fence.task_id, worker) and
         match?(%{status: "running", checkpoint: %{"name" => "code"}}, task) and
         task.checkpoint["attempt_id"] == fence.attempt_id and not CodeMode.legacy?(task) and
         Tool.selected?("code", state.docs[worker.conv_id]["agent"]["tools"]) do
      {:ok, task, worker}
    else
      {:error, "stale_invocation", "Code invocation is no longer active or authorized."}
    end
  end

  defp call_limit(%{phase: :prepare}, %{code_mode_calls: count}) when count >= 256,
    do: {:error, "call_limit", "A code invocation supports at most 256 host calls."}

  defp call_limit(_request, _worker), do: :ok

  defp resolve(%{function: function, args: args}, task, state)
       when is_binary(function) and is_map(args) and not is_struct(args) do
    cid = task.checkpoint["conversation_id"]
    scope = CodeMode.catalogue_scope(state, cid)

    with {:ok, module, defaults, fingerprint} <- resolve_function(function, scope),
         :ok <- supported(module),
         {:ok, args} <- validate(module, Map.merge(args, defaults)),
         :ok <- approved(module, state.docs[cid]["agent"]) do
      {:ok,
       %{
         function: function,
         module: module,
         args: args,
         fingerprint: fingerprint,
         scope: scope,
         env: state.execution_env,
         env_id: state.env_id,
         lease_server: state.workspace_lease,
         holder: {state.session_id, cid}
       }}
    end
  end

  defp resolve(_request, _task, _state),
    do:
      {:error, "invalid_arguments", "Host calls require a function ID and JSON object arguments."}

  defp resolve_function("$discover", scope) do
    if "discover" in scope.capabilities do
      {:ok, H.Tools.Discover, %{}, "discover"}
    else
      {:error, "function_unavailable", "Discovery is not authorized for this conversation."}
    end
  end

  defp resolve_function(function, _scope) when function in ["agents.wait", "signals.wait"],
    do:
      {:error, "unsupported_function",
       "Use the direct subagent or wait_signal tool outside code."}

  defp resolve_function(function, scope) do
    with {:ok, snapshot} <- Catalogue.snapshot(scope),
         {:ok, module, defaults} <- Catalogue.resolve(function, snapshot),
         {:ok, fingerprint} <- Catalogue.fingerprint(function, snapshot) do
      {:ok, module, defaults, fingerprint}
    else
      {:error, _} ->
        {:error, "function_unavailable", "Function is unavailable under current grants."}
    end
  end

  defp supported(module) when module in [H.Tools.Subagent, H.Tools.WaitSignal, H.Tools.Code],
    do:
      {:error, "unsupported_function",
       "This tool requires direct coordinator dispatch outside code."}

  defp supported(_), do: :ok

  defp validate(module, args) do
    case Tool.validate_args(module, args) do
      {:ok, validated} ->
        {:ok, validated}

      {:error, message} ->
        {:error, "invalid_arguments", "Invalid host call arguments: #{message}"}
    end
  end

  defp approved(module, agent) do
    # Outer approval is not blanket approval of dynamically computed inner calls.
    if Approval.requires_approval?(module, module.name(), %{memos: %{}}, agent) do
      {:error, "approval_required",
       "Call #{module.name()} directly outside code to request owner approval, then submit new code. No inner effect was started."}
    else
      :ok
    end
  end

  defp unchanged(%{phase: :prepare}, _dispatch), do: :ok
  defp unchanged(%{fingerprint: pin}, %{fingerprint: pin}), do: :ok

  defp unchanged(_, _),
    do:
      {:error, "contract_changed", "Function contract changed before execution. Submit new code."}

  defp bind_cwd(dispatch) do
    if dispatch.module in [H.Tools.Read, H.Tools.Write, H.Tools.Edit, H.Tools.Bash] or
         dispatch.module.mutating?() do
      cwd = dispatch.args["cwd"] || ExecutionEnv.cwd(dispatch.env)

      case ExecutionEnv.bind_canonical_cwd(dispatch.env, cwd) do
        {:ok, env} ->
          {:ok, env}

        {:error, _} ->
          {:error, "invalid_cwd", "Host call cwd must be an existing absolute directory."}
      end
    else
      {:ok, dispatch.env}
    end
  end

  defp acquire_lease(%{module: module} = dispatch, env) do
    if module.mutating?() do
      key = {dispatch.env_id, ExecutionEnv.cwd(env)}

      case WorkspaceLease.safe_acquire(dispatch.lease_server, key, dispatch.holder, self()) do
        :ok ->
          {:ok, key}

        {:error, _} ->
          {:error, "workspace_busy",
           "Workspace lease unavailable. Retry after the current writer finishes, using the same cwd."}
      end
    else
      {:ok, nil}
    end
  end

  defp release_lease(_dispatch, nil), do: :ok

  defp release_lease(dispatch, key),
    do: WorkspaceLease.safe_release(dispatch.lease_server, key, dispatch.holder)

  defp execute(%{function: "$discover"} = dispatch, context) do
    case dispatch.module.execute(dispatch.args, context) do
      {:ok, output} ->
        {:ok, output.details}

      {:error, output} ->
        {:error, output.diagnostic || "discovery_failed", "Discovery request failed."}
    end
  end

  defp execute(dispatch, context) do
    case dispatch.module.execute(dispatch.args, context) do
      {status, output} when status in [:ok, :error] ->
        result = Result.from_output(dispatch.function, output)

        if status == :error or result["is_error"] do
          code = result["diagnostic"]
          code = if is_binary(code) and byte_size(code) <= 80, do: code, else: "tool_failed"

          {:error, code,
           "Host tool call failed. Earlier effects remain; inspect arguments and retry explicitly."}
        else
          {:ok, result}
        end
    end
  end
end
