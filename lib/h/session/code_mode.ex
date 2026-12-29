defmodule H.Session.CodeMode do
  @moduledoc """
  Explicit prepare/execute/reduce lifecycle for bounded Code Mode plans.

  Only plain plans and committed result references survive restart. Interpreter
  stacks do not. Child effects use ordinary tool admission, approvals and leases.
  """

  alias H.{Document, Storage, Task, Tool}
  alias H.CodeMode.{Catalogue, Plan}
  alias H.Session.Server.{ConversationEvents, Generation, StagedBatch, State, Tools}

  @max_results_bytes 262_144

  def offered_specs(specs, "code_mode"), do: Enum.reject(specs, &(&1.name == "search_history"))
  def offered_specs(specs, _), do: specs

  def capabilities(state, cid) do
    selected = state.docs[cid]["agent"]["tools"]
    state.tools |> Map.keys() |> Enum.filter(&Tool.selected?(&1, selected)) |> Enum.sort()
  end

  def child?(task), do: is_integer(task.checkpoint["code_parent_id"])
  def plan?(task), do: task.checkpoint["code_plan"] != nil

  def result_kind(task), do: if(child?(task), do: "code_result", else: "tool_result")

  def entry_data(task, data, tasks) do
    data =
      if child?(task),
        do: Map.put(data, "code_parent_id", to_string(task.checkpoint["code_parent_id"])),
        else: data

    if plan?(task) do
      execution = H.CodeMode.ExecutionView.build(%{task | status: "terminal"}, tasks)

      Map.update(
        data,
        "details",
        %{"execution" => execution},
        &Map.put(&1, "execution", execution)
      )
    else
      data
    end
  end

  def worker_context(task, state, cid) do
    %{
      code_mode_capabilities: capabilities(state, cid),
      code_mode_runtime: Map.get(state, :code_mode_runtime, []),
      code_mode_results: task.checkpoint["code_results"] || []
    }
  end

  def worker_arguments(%{checkpoint: %{"phase" => "code_reduce"} = cp}, _args) do
    %{"source" => cp["code_plan"]["reduce"], "input" => cp["arguments"]["input"]}
  end

  def worker_arguments(_task, args), do: args

  def plan_output?(task, {:ok, out}) do
    task.checkpoint["name"] == "code" and not plan?(task) and
      out[:is_error] != true and Plan.result?(get_in(out, [:details, "code_value"]))
  end

  def plan_output?(_, _), do: false

  def stage_plan(task, value, state) do
    cid = task.checkpoint["conversation_id"]

    case Plan.validate(value, capabilities(state, cid)) do
      {:ok, plan} ->
        prepare_plan(task, plan, state)

      {:error, message} ->
        Tools.stage_done(
          task.id,
          :none,
          {:tool_result, 0, {:error, H.Tools.Code.error("invalid_plan", message)}},
          state
        )
    end
  end

  defp prepare_plan(task, plan, state) do
    now = System.system_time(:millisecond)
    cid = task.checkpoint["conversation_id"]

    {children, state} =
      plan["operations"]
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {operation, index}, acc ->
        {:ok, id, store} = Storage.mint_id(acc.store)
        {:ok, mod, defaults} = Catalogue.resolve(operation["function"], capabilities(acc, cid))
        args = Map.merge(operation["arguments"], defaults)

        child =
          Task.new(%{
            id: id,
            kind: "tool_call",
            owner: {:task, task.id},
            checkpoint: %{
              "conversation_id" => cid,
              "assistant_entry_id" => task.checkpoint["assistant_entry_id"],
              "call_id" => "code_#{task.id}_#{index}",
              "name" => mod.name(),
              "arguments" => args,
              "index" => index,
              "phase" => "pending",
              "replay" => Atom.to_string(mod.replay()),
              "code_parent_id" => task.id,
              "function" => operation["function"],
              "label" => operation["label"] || operation["function"],
              "code_child_agent" => child_agent_policy(state, cid, length(plan["operations"]))
            },
            created_at: now
          })

        {child, State.put_task(%{acc | store: store}, child)}
      end)

    parent =
      Task.start_waiting(task, now, %{
        "phase" => "code_plan",
        "code_plan" => plan,
        "code_child_ids" => Enum.map(children, & &1.id),
        "code_results" => []
      })

    live =
      Enum.reduce(children, state.docs[cid]["live"], fn child, acc ->
        put_in(acc, ["tools", child.checkpoint["call_id"]], %{
          "id" => child.checkpoint["call_id"],
          "name" => child.checkpoint["name"],
          "status" => "pending",
          "output" => "",
          "code_parent_id" => to_string(task.id),
          "label" => child.checkpoint["label"]
        })
      end)

    live = State.put_tool_status(live, task.checkpoint["call_id"], "waiting")
    state = state |> State.put_task(parent) |> State.put_doc(cid, "live", live)
    writes = Enum.map([parent | children], &{:put_task, &1})
    {next_writes, state, effects} = advance(parent, state, now)
    batch(task.id, cid, writes ++ next_writes, [], effects, state)
  end

  defp child_agent_policy(state, cid, count) do
    agent = state.docs[cid]["agent"]
    granted = capabilities(state, cid)
    budget = Map.get(agent, "budget") || %{}

    remaining_budget =
      case parent_owner_generation(state, cid) do
        nil ->
          budget

        generation ->
          start_cost = generation.checkpoint["run_start_cost"] || 0.0

          spent =
            max(0.0, (state.docs[cid]["usage"]["cost"] || 0.0) - start_cost) +
              reserved_cost(state, budget_id(generation))

          if is_number(budget["max_cost_usd"]),
            do: Map.put(budget, "max_cost_usd", max(0.0, budget["max_cost_usd"] - spent)),
            else: budget
      end

    budget = remaining_budget

    child_budget = %{
      "max_turns" => min(budget["max_turns"] || 8, 8),
      "max_elapsed_ms" => min(budget["max_elapsed_ms"] || 300_000, 300_000)
    }

    child_budget =
      if is_number(budget["max_cost_usd"]),
        do: Map.put(child_budget, "max_cost_usd", budget["max_cost_usd"] / max(count, 1)),
        else: child_budget

    %{
      "tools" => Enum.filter(["read", "search_history"], &(&1 in granted)),
      "approval_policy" => agent["approval_policy"] || "never",
      "budget" => child_budget
    }
  end

  # Reservations are conservative, run-scoped and never refunded: child provider
  # calls can overshoot their turn-boundary ceiling. Persist with dispatch intent.
  def budget_id(generation), do: generation.checkpoint["run_budget_id"] || generation.id

  def reserved_cost(state, generation_id) do
    Enum.reduce(state.tasks, 0.0, fn {_id, task}, total ->
      if task.checkpoint["code_budget_generation"] == generation_id,
        do: total + (task.checkpoint["code_reserved_cost"] || 0.0),
        else: total
    end)
  end

  def prepare_child_dispatch(task, state, cid) do
    case task.checkpoint["code_child_agent"] do
      nil ->
        task

      ceiling ->
        parent = state.tasks[task.checkpoint["code_parent_id"]]
        {:task, generation_id} = parent.owner
        current = child_agent_policy(state, cid, length(parent.checkpoint["code_child_ids"]))
        tools = Enum.filter(ceiling["tools"], &(&1 in current["tools"]))

        approvals =
          Enum.uniq(
            approval_names(ceiling["approval_policy"]) ++
              approval_names(current["approval_policy"])
          )

        budget = Map.merge(ceiling["budget"], current["budget"], fn _, a, b -> min(a, b) end)
        policy = %{"tools" => tools, "approval_policy" => approvals, "budget" => budget}

        checkpoint =
          task.checkpoint
          |> Map.put("code_child_agent", policy)
          |> Map.put("code_budget_generation", budget_id(state.tasks[generation_id]))
          |> Map.put("code_reserved_cost", budget["max_cost_usd"] || 0.0)

        %{task | checkpoint: checkpoint}
    end
  end

  # Audit children only have these nonmutating tools. A mutating-only gate
  # therefore adds no gates, while explicit read/history gates remain sticky.
  defp approval_names(names) when is_list(names), do: names
  defp approval_names(_), do: []

  defp parent_owner_generation(state, cid) do
    Enum.find_value(state.tasks, fn {_id, t} ->
      if t.kind == "generation" and t.owner == {:conversation, cid} and t.status != "terminal",
        do: t
    end)
  end

  def stage_child_settled(cid, child, entry, state, now, base_effects) do
    entry = %{
      entry
      | kind: "code_result",
        data: Map.put(entry.data, "code_parent_id", to_string(child.checkpoint["code_parent_id"]))
    }

    parent = state.tasks[child.checkpoint["code_parent_id"]]
    result = H.CodeMode.Result.from_entry(child, entry)
    results = (parent.checkpoint["code_results"] || []) ++ [result]
    oversized? = byte_size(JSON.encode!(results)) > @max_results_bytes

    parent =
      put_in(
        parent.checkpoint["code_results"],
        if(oversized?, do: parent.checkpoint["code_results"], else: results)
      )

    parent =
      if oversized?, do: put_in(parent.checkpoint["code_failure"], "result_limit"), else: parent

    state = State.put_task(state, parent)
    {writes, state, effects} = advance(parent, state, now)

    batch(
      child.id,
      cid,
      [{:append_entry, entry}, {:put_task, child}, {:put_task, parent}] ++ writes,
      [entry],
      base_effects ++ effects,
      state
    )
  end

  defp advance(parent, state, now) do
    children = Enum.map(parent.checkpoint["code_child_ids"], &state.tasks[&1])

    failed? =
      Enum.any?(
        children,
        &(&1.status == "terminal" and (&1.cancelled or &1.outcome["is_error"] == true))
      )

    stop? =
      parent.checkpoint["code_failure"] != nil or
        (failed? and parent.checkpoint["code_plan"]["on_error"] == "stop")

    {cancel_writes, state} =
      if stop? do
        Enum.reduce(children, {[], state}, fn child, {writes, acc} ->
          if child.status == "pending" do
            skipped =
              Task.complete(
                child,
                %{"status" => "skipped", "is_error" => true, "diagnostic" => "upstream_failed"},
                now
              )

            live =
              State.put_tool_status(
                acc.docs[child.checkpoint["conversation_id"]]["live"],
                child.checkpoint["call_id"],
                "skipped"
              )

            {[{:put_task, skipped} | writes],
             acc
             |> State.put_task(skipped)
             |> State.put_doc(child.checkpoint["conversation_id"], "live", live)}
          else
            {writes, acc}
          end
        end)
      else
        {[], state}
      end

    current = Enum.map(parent.checkpoint["code_child_ids"], &state.tasks[&1])
    cid = parent.checkpoint["conversation_id"]

    cond do
      Enum.all?(current, &(&1.status == "terminal")) ->
        {writes, state, effects} = finish_or_reduce(parent, state, now, failed? or stop?)
        {cancel_writes ++ writes, state, effects}

      Enum.any?(current, &(&1.status in ["running", "waiting", "sleeping"])) ->
        {cancel_writes, state, []}

      true ->
        next = Enum.find(current, &(&1.status == "pending"))
        {cancel_writes, state, [{:spawn_tool, cid, next.id}]}
    end
  end

  defp finish_or_reduce(parent, state, now, failed?) do
    cid = parent.checkpoint["conversation_id"]
    reducer = parent.checkpoint["code_plan"]["reduce"]

    reduce_errors? = parent.checkpoint["code_plan"]["on_error"] == "continue"

    if is_binary(reducer) and parent.checkpoint["code_failure"] == nil and
         (not failed? or reduce_errors?) do
      next = %{
        parent
        | status: "pending",
          checkpoint: Map.put(parent.checkpoint, "phase", "code_reduce"),
          updated_at: now
      }

      state = State.put_task(state, next)
      {[{:put_task, next}], state, [{:spawn_tool, cid, next.id}]}
    else
      value = %{
        "results" => parent.checkpoint["code_results"],
        "complete" => not failed?,
        "planned" => length(parent.checkpoint["code_child_ids"])
      }

      out = H.Tools.Code.output(value)

      out =
        if failed?,
          do: %{
            out
            | is_error: true,
              diagnostic: parent.checkpoint["code_failure"] || "plan_failed"
          },
          else: out

      {:batch, staged, state} =
        Tools.stage_done(parent.id, :none, {:tool_result, 0, {:ok, out}}, state)

      {staged.writes, state, staged.effects}
    end
  end

  defp batch(tid, cid, writes, entries, effects, state) do
    live = state.docs[cid]["live"]

    all_entries =
      Enum.flat_map(writes, fn
        {:append_entry, entry} -> [entry]
        _ -> []
      end)

    doc_ops =
      Enum.reduce(writes, %{"live" => [["replace", live]]}, fn
        {:put_doc, {:conversation, ^cid, name}, _}, acc ->
          Map.put(acc, name, [["replace", state.docs[cid][name]]])

        _, acc ->
          acc
      end)

    staged = %StagedBatch{
      raw_item: {:code_plan, tid},
      writes: writes ++ [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", live)}],
      conv_events: %{
        cid => %ConversationEvents{
          entries: Enum.uniq_by(entries ++ all_entries, & &1.id),
          doc_ops: doc_ops
        }
      },
      effects: effects
    }

    {:batch, staged, state}
  end

  def resume_effects(state) do
    state.tasks
    |> Map.values()
    |> Enum.filter(&(plan?(&1) and &1.status == "waiting"))
    |> Enum.flat_map(fn parent ->
      cid = parent.checkpoint["conversation_id"]
      children = Enum.map(parent.checkpoint["code_child_ids"], &state.tasks[&1])

      case Enum.find(children, &(&1.status != "terminal")) do
        %{status: "pending", id: id} ->
          [{:spawn_tool, cid, id}]

        %{
          status: "waiting",
          id: id,
          checkpoint: %{"name" => "subagent", "phase" => "waiting"},
          memos: %{"child_session_id" => child_sid}
        }
        when is_binary(child_sid) ->
          [{:resume_subagent, cid, id}]

        _ ->
          []
      end
    end)
  end

  def reconcile(state, now, pending_writes \\ []) do
    entries = Map.new(for {:append_entry, entry} <- pending_writes, do: {entry.id, entry})

    parents =
      state.tasks
      |> Map.values()
      |> Enum.filter(&(plan?(&1) and &1.status == "waiting"))
      |> Enum.sort_by(& &1.id)

    Enum.reduce(parents, {[], state, []}, fn parent, {writes, acc, effects} ->
      {parent, acc} = restore_results(parent, acc, entries)
      {next, acc, eff} = advance(parent, State.put_task(acc, parent), now)
      {writes ++ [{:put_task, parent}] ++ next, acc, effects ++ eff}
    end)
  end

  defp restore_results(parent, state, entries) do
    known = MapSet.new(parent.checkpoint["code_results"] || [], & &1["task_id"])

    Enum.reduce(parent.checkpoint["code_child_ids"], {parent, state}, fn id, {p, acc} ->
      child = acc.tasks[id]

      if child.status == "terminal" and not MapSet.member?(known, to_string(id)) and
           is_integer(child.outcome["entry_id"]) do
        stored =
          case Map.fetch(entries, child.outcome["entry_id"]) do
            {:ok, entry} -> {:ok, entry, acc.store}
            :error -> Storage.get_entry(acc.store, child.outcome["entry_id"])
          end

        case stored do
          {:ok, entry, store} when is_map(entry) ->
            results = p.checkpoint["code_results"] ++ [H.CodeMode.Result.from_entry(child, entry)]

            if byte_size(JSON.encode!(results)) <= @max_results_bytes,
              do: {put_in(p.checkpoint["code_results"], results), %{acc | store: store}},
              else: {put_in(p.checkpoint["code_failure"], "result_limit"), %{acc | store: store}}

          _ ->
            {put_in(p.checkpoint["code_failure"], "missing_result"), acc}
        end
      else
        {p, acc}
      end
    end)
  end

  def descendants(task, state) do
    Enum.flat_map(task.checkpoint["code_child_ids"] || [], fn id ->
      [id | descendants(state.tasks[id], state)]
    end)
  end

  def admission_error(task, state, cid) do
    if child?(task) do
      parent = state.tasks[task.checkpoint["code_parent_id"]]
      {:task, generation_id} = parent.owner

      cond do
        parent.status == "terminal" ->
          {:error, "parent_terminal", "Code Mode plan is no longer active."}

        not Tool.selected?("code", state.docs[cid]["agent"]["tools"]) ->
          {:error, "capability_revoked", "Code Mode was disabled."}

        true ->
          case Generation.check_run_budget(
                 state.tasks[generation_id],
                 cid,
                 state,
                 System.system_time(:millisecond),
                 check_turns?: false
               ) do
            :ok -> :ok
            {:exceeded, failure} -> {:error, "budget_exceeded", failure["message"]}
          end
      end
    else
      :ok
    end
  end
end
