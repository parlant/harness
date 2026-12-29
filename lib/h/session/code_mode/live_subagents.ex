defmodule H.Session.CodeMode.LiveSubagents do
  @moduledoc false

  alias H.{Daemon, Storage}
  alias H.Daemon.Coordinator
  alias H.Session.CodeMode.Live
  alias H.Session.Server
  alias H.Session.Server.State
  alias H.Session.Subagents.Dispatch

  @key "code_subagent_ownership"
  @direct_cleanup "code_subagent_cleanup"
  @limit 32
  @session_limit 128
  @cleanup_concurrency 4
  @retry_max_ms 60_000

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

  def pending?(task), do: pending_records(task) != []

  # Each target runs independently: a suspended target cannot delay another
  # acknowledgment. Runtime backoff is disposable; only cancellation is retried.
  def cleanup(%{storage_failed: true} = state), do: state

  def cleanup(state) do
    state = state |> Map.put(:code_subagent_cleanup_timer, nil) |> prune_plans()
    now = System.monotonic_time(:millisecond)
    jobs = reap_jobs(Map.get(state, :code_subagent_cleanup_jobs, %{}), now)
    slots = @cleanup_concurrency - Enum.count(jobs, fn {_, job} -> is_pid(job.pid) end)

    ready =
      for {_id, task} <- state.tasks,
          pending?(task),
          closed?(task, state),
          record <- pending_records(task),
          key = {task.id, record},
          ready_job?(jobs[key], now),
          do: key

    jobs =
      Enum.reduce(Enum.take(ready, max(slots, 0)), jobs, fn key, jobs ->
        token = make_ref()

        spec = %{
          owner: self(),
          incarnation: state.incarnation,
          key: key,
          token: token,
          opts: Dispatch.child_daemon_opts(state)
        }

        previous = jobs[key] || %{failures: 0}

        case Task.Supervisor.start_child(state.task_sup, __MODULE__, :cancel_record, [spec]) do
          {:ok, pid} ->
            Map.put(jobs, key, %{
              pid: pid,
              token: token,
              failures: previous.failures,
              next_at: now
            })

          _ ->
            Map.put(
              jobs,
              key,
              retry_job(%{pid: nil, token: token, failures: previous.failures, next_at: now}, now)
            )
        end
      end)

    state = Map.put(state, :code_subagent_cleanup_jobs, jobs)

    if Enum.any?(state.tasks, fn {_id, task} -> pending?(task) end),
      do: schedule(state),
      else: state
  end

  def cancel_record(spec) do
    {_id, record} = spec.key
    result = cancel(record, spec.opts)
    send(spec.owner, {:code_subagent_cleaned, spec.incarnation, [{spec.key, spec.token, result}]})
  end

  def cleaned(_, _, %{storage_failed: true} = state), do: state

  def cleaned(incarnation, results, %{incarnation: incarnation} = state) do
    state =
      Enum.reduce_while(results, state, fn {key, token, success?}, state ->
        case get_in(state, [:code_subagent_cleanup_jobs, key]) do
          %{token: ^token} = job ->
            case acknowledge(key, success?, job, state) do
              {:ok, state} -> {:cont, state}
              {:error, state} -> {:halt, state}
            end

          _ ->
            {:cont, state}
        end
      end)

    unless state.storage_failed, do: State.report_catalog_active(state)
    state
  end

  def cleaned(_, _, state), do: state

  def schedule(state) do
    if Map.get(state, :code_subagent_cleanup_timer) do
      state
    else
      jobs = Map.get(state, :code_subagent_cleanup_jobs, %{})
      now = System.monotonic_time(:millisecond)
      # Check live scopes/worker deaths once per second; all-failed closed scopes
      # sleep until the next target backoff instead of hot polling indefinitely.
      watching? =
        Enum.any?(state.tasks, fn {_id, task} -> pending?(task) and not closed?(task, state) end)

      running? = Enum.any?(jobs, fn {_, job} -> is_pid(job.pid) end)

      delay =
        if watching? or running? or map_size(jobs) == 0 do
          1000
        else
          jobs |> Enum.map(fn {_, job} -> max(1000, job.next_at - now) end) |> Enum.min()
        end

      Map.put(
        state,
        :code_subagent_cleanup_timer,
        Process.send_after(self(), :code_subagent_cleanup, delay)
      )
    end
  end

  defp ready_job?(nil, _now), do: true
  defp ready_job?(%{pid: nil, next_at: at}, now), do: at <= now
  defp ready_job?(_, _), do: false

  defp reap_jobs(jobs, now) do
    Map.new(jobs, fn {key, job} ->
      if is_pid(job.pid) and not Process.alive?(job.pid),
        do: {key, retry_job(job, now)},
        else: {key, job}
    end)
  end

  defp retry_job(job, now) do
    failures = min(job.failures + 1, 7)
    delay = min(@retry_max_ms, 1000 * Integer.pow(2, failures - 1))
    %{job | pid: nil, failures: failures, next_at: now + delay}
  end

  defp acknowledge({id, record} = key, true, _job, state) do
    task = mark_cleaned(state.tasks[id], record)

    case persist(task, state) do
      {:ok, state} -> {:ok, Map.update!(state, :code_subagent_cleanup_jobs, &Map.delete(&1, key))}
      {:error, state} -> {:error, state}
    end
  end

  defp acknowledge(key, false, job, state) do
    job = retry_job(job, System.monotonic_time(:millisecond))
    {:ok, put_in(state.code_subagent_cleanup_jobs[key], job)}
  end

  # An exact cancellation can cross a direct wait without adding another
  # ownership record/workflow. Its already-durable memo is the target, and the
  # terminal abort reason is the intent. Only completion needs a memo marker.
  defp pending_records(task) do
    live = Enum.filter(Map.get(task.memos, @key, []), &(&1["cleanup"] == "pending"))

    case task do
      %{
        kind: "tool_call",
        status: "terminal",
        abort_reason: "code_scope_closed",
        memos:
          %{
            "mode" => "wait",
            "child_session_id" => sid,
            "child_request_id" => rid
          } = memos
      }
      when is_binary(sid) and is_binary(rid) ->
        if memos[@direct_cleanup] == "done" do
          live
        else
          [
            %{
              "session_id" => sid,
              "conversation_id" => memos["child_conversation_id"] || 1,
              "request_id" => rid
            }
            | live
          ]
        end

      _ ->
        live
    end
  end

  defp mark_cleaned(task, %{"cleanup" => "pending"} = record) do
    updated =
      Enum.map(task.memos[@key], fn existing ->
        if existing == record, do: Map.put(existing, "cleanup", "done"), else: existing
      end)

    %{task | memos: Map.put(task.memos, @key, updated)}
  end

  defp mark_cleaned(task, _record),
    do: %{task | memos: Map.put(task.memos, @direct_cleanup, "done")}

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
    count =
      Enum.reduce(state.tasks, 0, fn {_id, task}, n ->
        n + Enum.count(Map.get(task.memos, @key, []), &(&1["cleanup"] == "pending"))
      end)

    cond do
      count >= @session_limit ->
        {:error, "session_child_limit",
         "This session already has 128 pending child cancellation obligations."}

      length(Map.get(state.tasks[fence.task_id].memos, @key, [])) >= @limit ->
        {:error, "child_limit", "A code invocation owns at most 32 submissions."}

      true ->
        :ok
    end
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
    cid = task.checkpoint["conversation_id"]
    selected = get_in(state.docs, [cid, "agent", "tools"])

    revoked? =
      not H.Tool.selected?("code", selected) or not H.Tool.selected?("subagent", selected)

    task.status != "running" or revoked? or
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
