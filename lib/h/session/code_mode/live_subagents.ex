defmodule H.Session.CodeMode.LiveSubagents do
  @moduledoc false

  alias H.{Daemon, Storage}
  alias H.Daemon.Coordinator
  alias H.Session.CodeMode.Live
  alias H.Session.Server
  alias H.Session.Server.State
  alias H.Session.Subagents.Dispatch

  @key "code_subagent_ownership"
  @limit 32

  def call(fence, args) do
    with {:ok, plan} <- Server.code_subagent(fence.server, {:prepare, fence, args}),
         :ok <- create(plan),
         {:ok, _} <- Server.code_subagent(fence.server, {:own, fence, args, plan.identity}),
         {:ok, result} <- dispatch(plan) do
      {:ok, output(plan, result)}
    else
      {:error, code, message} ->
        {:error, code, message}

      {:error, _} ->
        {:error, "subagent_failed",
         "Subagent operation failed; inspect the child before retrying."}
    end
  catch
    :exit, _ ->
      {:error, "interrupted", "Subagent invocation interrupted. Owned work will be cancelled."}
  end

  def handle({:prepare, fence, args}, pid, state) do
    with {:ok, state} <- authorize(fence, args, pid, state),
         :ok <- valid_mode(args),
         :ok <- capacity(fence, args, state),
         :ok <- budget(fence, args, state),
         task = state.tasks[fence.task_id],
         {:ok, plan} <-
           Dispatch.prepare_live(task.checkpoint["conversation_id"], task, args, state) do
      state = prune_plans(state)

      state =
        Map.update(
          state,
          :live_subagent_plans,
          %{pid => {plan.identity, args}},
          &Map.put(&1, pid, {plan.identity, args})
        )

      {{:ok, plan}, state}
    else
      error -> {error, state}
    end
  end

  def handle({:own, fence, args, identity}, pid, state) do
    with {:ok, state} <- authorize(fence, args, pid, state),
         :ok <- valid_mode(args),
         :ok <- capacity(fence, args, state),
         :ok <- budget(fence, args, state),
         :ok <- prepared_identity(pid, identity, args, state) do
      state = Map.update!(state, :live_subagent_plans, &Map.delete(&1, pid))

      if args["mode"] == "wait" do
        task = state.tasks[fence.task_id]
        records = Map.get(task.memos, @key, [])
        identity = Map.put(identity, "cleanup", "pending")
        task = %{task | memos: Map.put(task.memos, @key, [identity | records])}

        case persist(task, state) do
          {:ok, state} ->
            {{:ok, %{}}, schedule(state)}

          {:error, state} ->
            {{:error, "storage_failed", "Ownership could not be committed."}, state}
        end
      else
        {{:ok, %{}}, state}
      end
    else
      error -> {error, state}
    end
  end

  def pending?(task), do: Enum.any?(Map.get(task.memos, @key, []), &(&1["cleanup"] == "pending"))

  # Cross-session calls run outside the parent coordinator and storage commits.
  # The persisted pending identity survives worker/VM death and can be retried.
  def cleanup(state) do
    state = state |> Map.put(:code_subagent_cleanup_timer, nil) |> prune_plans()
    worker = Map.get(state, :code_subagent_cleanup_worker)

    records =
      for {_id, task} <- state.tasks,
          pending?(task),
          closed?(task, state),
          record <- task.memos[@key],
          record["cleanup"] == "pending",
          do: {task.id, record}

    state =
      if records != [] and not (is_pid(worker) and Process.alive?(worker)) do
        spec = %{
          owner: self(),
          incarnation: state.incarnation,
          records: records,
          opts: Dispatch.child_daemon_opts(state)
        }

        case Task.Supervisor.start_child(state.task_sup, __MODULE__, :cancel_records, [spec]) do
          {:ok, pid} -> Map.put(state, :code_subagent_cleanup_worker, pid)
          _ -> state
        end
      else
        state
      end

    if Enum.any?(state.tasks, fn {_id, task} -> pending?(task) end),
      do: schedule(state),
      else: state
  end

  def cancel_records(spec) do
    completed = for {id, record} <- spec.records, cancel(record, spec.opts), do: {id, record}
    send(spec.owner, {:code_subagent_cleaned, spec.incarnation, completed})
  end

  def cleaned(incarnation, records, %{incarnation: incarnation} = state) do
    state =
      Enum.reduce(records, state, fn {id, record}, state ->
        task = state.tasks[id]

        updated =
          Enum.map(task.memos[@key], fn existing ->
            if existing == record, do: Map.put(existing, "cleanup", "done"), else: existing
          end)

        task = %{task | memos: Map.put(task.memos, @key, updated)}

        case persist(task, state) do
          {:ok, state} -> state
          {:error, state} -> state
        end
      end)

    State.report_catalog_active(state)
    state
  end

  def cleaned(_, _, state), do: state

  def schedule(state) do
    if Map.get(state, :code_subagent_cleanup_timer) do
      state
    else
      Map.put(
        state,
        :code_subagent_cleanup_timer,
        Process.send_after(self(), :code_subagent_cleanup, 100)
      )
    end
  end

  defp prune_plans(state) do
    Map.update(state, :live_subagent_plans, %{}, fn plans ->
      Map.filter(plans, fn {pid, _} -> Process.alive?(pid) end)
    end)
  end

  defp authorize(fence, args, pid, state) do
    function = "agents." <> (args["mode"] || "wait")
    task = state.tasks[fence.task_id]
    cid = if task, do: task.checkpoint["conversation_id"], else: nil

    scope =
      if cid,
        do: H.Session.CodeMode.catalogue_scope(state, cid),
        else: %{capabilities: [], tools: state.tools}

    with {:ok, snapshot} <- H.CodeMode.Catalogue.snapshot(scope),
         {:ok, fingerprint} <- H.CodeMode.Catalogue.fingerprint(function, snapshot) do
      request = %{
        fence: fence,
        function: function,
        args: Map.delete(args, "mode"),
        phase: :execute,
        fingerprint: fingerprint
      }

      case Live.authorize(request, pid, state) do
        {:ok, next} -> {:ok, next}
        {error, _state} -> error
      end
    else
      _ ->
        {:error, "function_unavailable", "Subagent function is unavailable under current grants."}
    end
  end

  defp prepared_identity(pid, identity, args, state) do
    if get_in(state, [:live_subagent_plans, pid]) == {identity, args},
      do: :ok,
      else: {:error, "stale_invocation", "Subagent identity was not prepared by this callback."}
  end

  defp valid_mode(%{"mode" => "await", "session_id" => sid, "request_id" => rid})
       when is_binary(sid) and is_binary(rid) and byte_size(rid) in 1..256, do: :ok

  defp valid_mode(%{"mode" => mode}) when mode in ["wait", "start"], do: :ok

  defp valid_mode(_),
    do:
      {:error, "invalid_arguments",
       "Use wait/start with a prompt, or await with explicit session_id and request_id."}

  defp budget(fence, %{"mode" => mode}, state) when mode in ["wait", "start"] do
    task = state.tasks[fence.task_id]
    {:task, parent_id} = task.owner
    generation = state.tasks[parent_id]

    case H.Session.Server.Generation.Budget.check_run_budget(
           generation,
           task.checkpoint["conversation_id"],
           state,
           System.system_time(:millisecond),
           check_turns?: false
         ) do
      :ok -> :ok
      {:exceeded, _} -> {:error, "budget_exceeded", "Parent run budget is exhausted."}
    end
  end

  defp budget(_, _, _), do: :ok

  defp capacity(fence, %{"mode" => "wait"}, state) do
    if length(Map.get(state.tasks[fence.task_id].memos, @key, [])) < @limit,
      do: :ok,
      else: {:error, "child_limit", "A code invocation owns at most 32 submissions."}
  end

  defp capacity(_, _, _), do: :ok

  defp create(%{create_params: nil}), do: :ok

  defp create(plan) do
    case Daemon.create_session(plan.create_params, plan.opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp dispatch(%{mode: "await"} = plan), do: watch(plan)

  defp dispatch(plan) do
    with {:ok, receipt} <-
           target(
             plan.identity,
             {:submit, plan.identity, plan.prompt, plan.mode == "wait"},
             plan.opts
           ) do
      if plan.mode == "start", do: {:ok, receipt}, else: watch(plan)
    end
  end

  defp watch(plan) do
    sid = plan.identity["session_id"]
    rid = plan.identity["request_id"]

    try do
      case Daemon.watch_submission(sid, rid, self(), plan.opts) do
        {:ok, {:settled, outcome}} ->
          {:ok, outcome}

        {:ok, {:pending, _}} ->
          receive do
            {:submission_settled, %{session_id: ^sid, request_id: ^rid}} ->
              Daemon.get_submission(sid, rid, plan.opts)
          end

        error ->
          error
      end
    after
      Daemon.unwatch_submission(sid, rid, plan.opts)
    end
  end

  defp output(plan, result) do
    failed? = result.status in ["unanswered", "withdrawn"]

    text =
      Map.get(result, :answer_text) || "Subagent #{plan.identity["session_id"]}: #{result.status}"

    %{
      content: [%{"type" => "text", "text" => text}],
      details: %{
        "child_session_id" => plan.identity["session_id"],
        "child_conversation_id" => to_string(plan.identity["conversation_id"]),
        "conversation_id" => to_string(plan.identity["conversation_id"]),
        "session_id" => plan.identity["session_id"],
        "request_id" => plan.identity["request_id"],
        "submission_id" => to_string(result.submission_id),
        "status" => result.status
      },
      is_error: failed?,
      diagnostic: if(failed?, do: result.reason || result.status)
    }
  end

  defp target(identity, operation, opts) do
    with {:ok, entry} <- Coordinator.lookup_active_session_entry(identity["session_id"], opts) do
      Coordinator.call_session(entry, opts, &Server.code_subagent_target(&1, operation))
    end
  end

  defp closed?(task, state) do
    task.status != "running" or
      not Enum.any?(state.workers, fn {_id, worker} ->
        worker.task_id == task.id and Process.alive?(worker.pid) and
          worker.deadline_mono_ms > System.monotonic_time(:millisecond)
      end)
  end

  defp cancel(identity, opts) do
    match?({:ok, _}, target(identity, {:cancel, identity}, opts))
  catch
    :exit, _ -> false
  end

  defp persist(task, state) do
    case Storage.commit(state.store, [[{:put_task, task}]]) do
      {:ok, %{seqs: [seq]}, store} ->
        {:ok, State.put_task(%{state | store: store, seq: seq}, task)}

      {:error, reason} ->
        send(self(), {:stop_storage_failed, reason})
        {:error, %{state | storage_failed: true}}
    end
  end
end
