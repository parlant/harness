defmodule H.Session.CodeMode.Live do
  @moduledoc false

  alias H.{ExecutionEnv, Tool, WorkspaceLease}
  alias H.CodeMode.{Catalogue, Result}
  alias H.Session.{CodeMode, Server}
  alias H.Session.Server.Tools.Approval

  @max_error_bytes 8192
  @error_truncation "\n[Error message truncated]"
  @error_fallback "Host tool call failed. Earlier effects remain; inspect arguments and retry explicitly."

  # Runtime runs up to 32 callbacks in linked, monitored children registered
  # by the outer worker before dispatch. Direct calls from the outer worker are
  # also accepted for embedded/fake evaluators. Neither handle is durable.
  def callback(fence, context) do
    fn function, args -> call(fence, context, function, args) end
  end

  def delegate(fence, child, owner, state) do
    with :ok <- delegation_owner(fence, owner, state),
         {:ok, _task, worker} <- active_worker(fence, owner, state),
         {:ok, delegates} <- available_delegate(worker, child) do
      {:ok, put_in(state.workers[fence.attempt_id].code_mode_call_pids, delegates)}
    else
      {:error, _, _} = error -> {error, state}
    end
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
      # Never use the conversation-reentrant lease key for concurrent callbacks.
      # This identity is runtime-only and unique even for direct evaluator calls.
      dispatch =
        Map.merge(dispatch, %{
          holder:
            {state.session_id, worker.conv_id,
             {:code_mode,
              %{
                incarnation: fence.incarnation,
                task_id: fence.task_id,
                attempt_id: fence.attempt_id,
                pid: pid,
                token: make_ref()
              }}},
          stop_pid: self()
        })

      reply = if request.phase == :prepare, do: {:ok, dispatch}, else: :ok
      {reply, state}
    else
      {:error, _, _} = error -> {error, state}
    end
  end

  # Stop requests use the full ephemeral holder and exact lease generation.
  # Do not gate cancellation on grants/deadlines/drain: expired work must still
  # be stoppable. Only this invocation's tool task is aborted, never its branch.
  def stop_holder_target(cwd, holder, lease_id, state) do
    with {:ok, tid, cid} <- stopping_invocation(holder, state),
         :ok <- current_stop_lease(cwd, holder, lease_id, state) do
      {:ok, tid, cid}
    end
  end

  defp stopping_invocation(
         {sid, cid,
          {:code_mode,
           %{incarnation: incarnation, task_id: tid, attempt_id: attempt, pid: pid, token: token}}},
         state
       )
       when is_pid(pid) and is_reference(token) do
    case {state.workers[attempt], state.tasks[tid]} do
      {%{task_id: ^tid, conv_id: ^cid} = worker,
       %{
         kind: "tool_call",
         status: "running",
         checkpoint: %{"name" => "code", "attempt_id" => ^attempt, "conversation_id" => ^cid}
       }} ->
        if sid == state.session_id and incarnation == state.incarnation and
             (pid == worker.pid or is_map_key(worker.code_mode_call_pids, pid)) and
             Process.alive?(pid), do: {:ok, tid, cid}, else: :stale

      _ ->
        :stale
    end
  end

  defp stopping_invocation(_holder, _state), do: :stale

  defp current_stop_lease(cwd, holder, lease_id, state) do
    if WorkspaceLease.safe_current?(state.workspace_lease, cwd, holder, lease_id),
      do: :ok,
      else: :stale
  end

  defp call(fence, _context, "signals.wait", args) do
    case H.Session.CodeMode.Signals.call(fence, args) do
      {:ok, output} -> {:ok, Result.from_output("signals.wait", output)}
      {:error, _, _} = error -> error
    end
  catch
    :exit, _ ->
      {:error, "interrupted", "Code invocation is no longer available. Submit new code."}
  end

  defp call(fence, context, function, args) do
    request = %{fence: fence, function: function, args: args, phase: :prepare}

    with {:ok, dispatch} <- Server.authorize_code_call(fence.server, request),
         {:ok, env} <- bind_cwd(dispatch),
         {:ok, lease} <- acquire_lease(dispatch, env) do
      try do
        request = Map.merge(request, %{phase: :execute, fingerprint: dispatch.fingerprint})

        with :ok <- Server.authorize_code_call(fence.server, request) do
          context =
            context
            |> Map.put(:env, env)
            |> Map.put(:workbench_server, dispatch.workbench_server)
            |> Map.put(:code_mode_fence, fence)
            |> Map.put(:code_mode_capabilities, dispatch.scope.capabilities)
            |> Map.put(:code_mode_tools, dispatch.scope.tools)
            |> Map.drop([:code_mode_call, :code_mode_call_start])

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

  defp active_worker(fence, pid, state) do
    task = state.tasks[fence.task_id]
    worker = state.workers[fence.attempt_id]

    if fence.incarnation == state.incarnation and
         match?(%{task_id: id} when id == fence.task_id, worker) and
         (pid == worker.pid or
            (is_map_key(worker.code_mode_call_pids, pid) and Process.alive?(pid))) and
         match?(%{status: "running", checkpoint: %{"name" => "code"}}, task) and
         task.checkpoint["attempt_id"] == fence.attempt_id and not CodeMode.legacy?(task) and
         Tool.selected?("code", state.docs[worker.conv_id]["agent"]["tools"]) and
         not H.Session.Server.State.draining?(state) do
      if System.monotonic_time(:millisecond) < worker.deadline_mono_ms,
        do: {:ok, task, worker},
        else:
          {:error, "invocation_expired",
           "Code invocation exceeded its execution deadline. Submit new code."}
    else
      {:error, "stale_invocation", "Code invocation is no longer active or authorized."}
    end
  end

  defp delegation_owner(fence, owner, state) do
    case state.workers[fence.attempt_id] do
      %{pid: ^owner} ->
        :ok

      _ ->
        {:error, "stale_invocation",
         "Only the active outer worker can delegate a Code Mode call."}
    end
  end

  defp available_delegate(worker, child) when is_pid(child) and node(child) == node() do
    delegates = Map.filter(worker.code_mode_call_pids, fn {pid, _} -> Process.alive?(pid) end)

    cond do
      child == worker.pid or not Process.alive?(child) ->
        {:error, "invalid_delegate", "Code Mode callback must be a live local child process."}

      map_size(delegates) >= 32 and not is_map_key(delegates, child) ->
        {:error, "call_limit", "A code invocation supports at most 32 concurrent host calls."}

      true ->
        {:ok, Map.put(delegates, child, true)}
    end
  end

  defp available_delegate(_worker, _child),
    do: {:error, "invalid_delegate", "Code Mode callback must be a live local child process."}

  defp call_limit(%{phase: :prepare}, %{code_mode_calls: count}) when count >= 256,
    do: {:error, "call_limit", "A code invocation supports at most 256 host calls."}

  defp call_limit(_request, _worker), do: :ok

  defp resolve(%{function: function, args: args}, task, state)
       when is_binary(function) and is_map(args) and not is_struct(args) do
    cid = task.checkpoint["conversation_id"]
    scope = CodeMode.catalogue_scope(state, cid)

    with {:ok, module, defaults, fingerprint, schema} <- resolve_function(function, scope),
         :ok <- supported(module),
         :ok <- validate_contract(args, schema),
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
         workbench_server: Map.get(state, :workbench),
         holder: {state.session_id, cid}
       }}
    end
  end

  defp resolve(_request, _task, _state),
    do:
      {:error, "invalid_arguments", "Host calls require a function ID and JSON object arguments."}

  defp resolve_function("$discover", scope) do
    if "discover" in scope.capabilities do
      {:ok, H.Tools.Discover, %{}, "discover", H.Tools.Discover.parameters_schema()}
    else
      {:error, "function_unavailable", "Discovery is not authorized for this conversation."}
    end
  end

  defp resolve_function(function, scope) do
    with {:ok, snapshot} <- Catalogue.snapshot(scope),
         {:ok, module, defaults} <- Catalogue.resolve(function, snapshot),
         {:ok, fingerprint} <- Catalogue.fingerprint(function, snapshot) do
      {:ok, module, defaults, fingerprint, snapshot.by_id[function].definition["input_schema"]}
    else
      {:error, _} ->
        {:error, "function_unavailable", "Function is unavailable under current grants."}
    end
  end

  defp supported(module) when module in [H.Tools.Code],
    do:
      {:error, "unsupported_function",
       "This tool requires direct coordinator dispatch outside code."}

  defp supported(_), do: :ok

  defp validate_contract(args, schema) do
    case JSV.validate(args, JSV.build!(schema)) do
      {:ok, _} ->
        :ok

      {:error, _} ->
        {:error, "invalid_arguments",
         "Arguments do not match the advertised live function schema. Describe the function before retrying."}
    end
  end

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

      case WorkspaceLease.safe_acquire(
             dispatch.lease_server,
             key,
             dispatch.holder,
             self(),
             dispatch.stop_pid
           ) do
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
        tool_error(Result.from_output("$discover", output))
    end
  end

  defp execute(%{module: H.Tools.Subagent} = dispatch, context) do
    case H.Session.CodeMode.LiveSubagents.call(context.code_mode_fence, dispatch.args) do
      {:ok, output} -> {:ok, Result.from_output(dispatch.function, output)}
      {:error, _, _} = error -> error
    end
  end

  defp execute(dispatch, context) do
    case dispatch.module.execute(dispatch.args, context) do
      {status, output} when status in [:ok, :error] ->
        result = Result.from_output(dispatch.function, output)

        if status == :error do
          tool_error(result)
        else
          {:ok, result}
        end
    end
  end

  defp tool_error(result) do
    code = result["diagnostic"]
    code = if is_binary(code) and byte_size(code) in 1..80, do: code, else: "tool_failed"

    message =
      result["content"]
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} when is_binary(text) -> [text]
        _ -> []
      end)
      |> Enum.join("\n")
      |> String.trim()

    message = if message == "", do: @error_fallback, else: message
    {:error, code, bound_error_message(message)}
  end

  defp bound_error_message(message) when byte_size(message) <= @max_error_bytes, do: message

  defp bound_error_message(message) do
    # Projection already guarantees valid UTF-8. Only the final codepoint can
    # be split by this byte limit; drop it rather than returning invalid JSON.
    prefix = binary_part(message, 0, @max_error_bytes - byte_size(@error_truncation))
    String.replace_invalid(prefix, "") <> @error_truncation
  end
end
