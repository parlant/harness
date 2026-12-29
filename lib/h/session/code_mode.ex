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

  @doc "Filters exposure without changing the underlying authorization grants."
  @spec offered_specs([map()], String.t() | nil, keyword()) :: [map()]
  def offered_specs(specs, harness_id, opts \\ [])

  def offered_specs(specs, harness_id, opts)
      when harness_id in ["code_mode", "editor_code_mode"] do
    scope = Keyword.get(opts, :code_mode_scope, %{capabilities: [], tools: %{}})

    names = Map.get(scope, :capabilities, [])

    if "code" in names and "discover" in names do
      # The subagent adapter covers only new read-only waits, not the direct
      # tool's existing-child start/steer/abort controls. Retain that descriptor.
      deferred = H.CodeMode.Binding.names(scope) -- ["subagent"]

      hidden =
        if Keyword.get(opts, :code_mode_exposure, :on) == :only,
          do: deferred,
          else: Enum.filter(deferred, &(&1 == "search_history"))

      Enum.reject(specs, &(&1.name in hidden))
    else
      specs
    end
  end

  def offered_specs(specs, _harness_id, _opts), do: specs

  @doc "Builds the host-owned, runtime-only catalogue scope from current grants."
  @spec catalogue_scope(map(), pos_integer()) :: map()
  def catalogue_scope(state, cid),
    do: %{capabilities: capabilities(state, cid), tools: state.tools}

  @doc "Builds trusted prompt options without persisting modules or granting capabilities."
  @spec context_options(map(), pos_integer()) :: keyword()
  def context_options(state, cid) do
    (state.daemon_opts || [])
    |> Keyword.take([
      :harnesses,
      :prepare_context_timeout_ms,
      :code_mode_inline_budget,
      :code_mode_exposure
    ])
    |> Keyword.put(:task_sup, state.task_sup)
    |> Keyword.put(:code_mode_scope, catalogue_scope(state, cid))
  end

  @doc "Returns sorted underlying tool names currently authorized for `cid`."
  @spec capabilities(map(), pos_integer()) :: [String.t()]
  def capabilities(state, cid) do
    selected = state.docs[cid]["agent"]["tools"]
    state.tools |> Map.keys() |> Enum.filter(&Tool.selected?(&1, selected)) |> Enum.sort()
  end

  @doc "Returns `true` when `task` is an owned child operation of a Code Mode plan."
  @spec child?(Task.t() | map()) :: boolean()
  def child?(task), do: is_integer(task.checkpoint["code_parent_id"])

  @doc "Returns `true` when `task` is an admitted Code Mode plan parent."
  @spec plan?(Task.t() | map()) :: boolean()
  def plan?(task), do: task.checkpoint["code_plan"] != nil

  @doc "Returns `\"code_result\"` for Code Mode child operations and `\"tool_result\"` otherwise."
  @spec result_kind(Task.t() | map()) :: String.t()
  def result_kind(task), do: if(child?(task), do: "code_result", else: "tool_result")

  @doc "Enriches committed tool result entry data with `code_parent_id` or outer `execution` DAG details."
  @spec entry_data(Task.t() | map(), map(), %{optional(pos_integer()) => Task.t() | map()}) ::
          map()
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

  @doc "Builds the Code Mode capability, runtime, and reducer-result fields for a tool worker context."
  @spec worker_context(Task.t() | map(), map(), pos_integer()) :: map()
  def worker_context(task, state, cid) do
    %{
      code_mode_capabilities: capabilities(state, cid),
      code_mode_tools: state.tools,
      code_mode_runtime: Map.get(state, :code_mode_runtime, []),
      code_mode_results: task.checkpoint["code_results"] || []
    }
  end

  @doc "Substitutes reducer source and original input when a plan parent enters `\"code_reduce\"`."
  @spec worker_arguments(Task.t() | map(), map()) :: map()
  def worker_arguments(%{checkpoint: %{"phase" => "code_reduce"} = cp}, _args) do
    %{"source" => cp["code_plan"]["reduce"], "input" => cp["arguments"]["input"]}
  end

  def worker_arguments(_task, args), do: args

  @doc "Returns `true` when an unpromoted `\"code\"` task returned an `h.code.plan` discriminator."
  @spec plan_output?(Task.t() | map(), term()) :: boolean()
  def plan_output?(task, {:ok, out}) do
    task.checkpoint["name"] == "code" and not plan?(task) and
      out[:is_error] != true and Plan.result?(get_in(out, [:details, "code_value"]))
  end

  def plan_output?(_, _), do: false

  @doc "Validates a candidate Code Mode plan and stages atomic parent/child task creation."
  @spec stage_plan(Task.t(), term(), map()) ::
          {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_plan(task, value, state) do
    cid = task.checkpoint["conversation_id"]

    with {:ok, snapshot} <- Catalogue.snapshot(catalogue_scope(state, cid)),
         {:ok, plan} <- Plan.validate(value, snapshot) do
      prepare_plan(task, plan, state, snapshot)
    else
      {:error, message} ->
        Tools.stage_done(
          task.id,
          :none,
          {:tool_result, 0, {:error, H.Tools.Code.error("invalid_plan", message)}},
          state
        )
    end
  end

  # Reservations are conservative, run-scoped and never refunded: child provider
  # calls can overshoot their turn-boundary ceiling. Persist with dispatch intent.
  @doc "Returns the stable run-scoped budget identifier preserved across auto-compaction."
  @spec budget_id(Task.t() | map()) :: pos_integer()
  def budget_id(generation), do: generation.checkpoint["run_budget_id"] || generation.id

  @doc "Sums non-refundable child USD cost reservations charged against `generation_id`."
  @spec reserved_cost(map(), pos_integer()) :: float()
  def reserved_cost(state, generation_id) do
    Enum.reduce(state.tasks, 0.0, fn {_id, task}, total ->
      if task.checkpoint["code_budget_generation"] == generation_id,
        do: total + (task.checkpoint["code_reserved_cost"] || 0.0),
        else: total
    end)
  end

  @doc "Intersects prepared and current child grants/approvals/budgets and records cost reservation."
  @spec prepare_child_dispatch(Task.t(), map(), pos_integer()) :: Task.t()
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

  @doc "Revalidates a not-yet-submitted child without changing its persisted policy or reservation."
  @spec resume_child_admission(Task.t(), map(), pos_integer()) ::
          :ok | {:error, String.t(), String.t()}
  def resume_child_admission(task, state, cid) do
    # The pending dispatch already owns its durable cost reservation. Recheck
    # against other reservations, not twice against its own allocation. This
    # temporary projection is never persisted and does not refund the budget.
    checked =
      if child?(task),
        do: put_in(state.tasks[task.id].checkpoint["code_reserved_cost"], 0.0),
        else: state

    with :ok <- admission_error(task, checked, cid) do
      if child?(task) do
        prepared = task.checkpoint["code_child_agent"]
        current = child_agent_policy(checked, cid, 1)
        prepared_tools = prepared["tools"] || []
        current_gates = approval_names(current["approval_policy"])
        prepared_gates = approval_names(prepared["approval_policy"])
        ceilings = current["budget"]

        policy_valid? =
          Enum.all?(prepared_tools, &(&1 in current["tools"])) and
            Enum.all?(current_gates, &(&1 in prepared_gates)) and
            Enum.all?(ceilings, fn {key, value} ->
              is_number(prepared["budget"][key]) and prepared["budget"][key] <= value
            end)

        if policy_valid?,
          do: :ok,
          else: {:error, "child_policy_changed", "Prepared child policy is no longer available."}
      else
        :ok
      end
    end
  end

  @doc "Commits a settled child `\"code_result\"` entry, projects reducer evidence, and advances the plan."
  @spec stage_child_settled(
          %{
            required(:cid) => pos_integer(),
            required(:task) => Task.t(),
            required(:entry) => H.Entry.t(),
            required(:effects) => [term()],
            optional(atom()) => term()
          },
          map(),
          integer()
        ) :: {:batch, StagedBatch.t(), map()}
  def stage_child_settled(
        %{cid: cid, task: child, entry: entry, effects: base_effects},
        state,
        now
      ) do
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
      %{
        task_id: child.id,
        cid: cid,
        writes: [{:append_entry, entry}, {:put_task, child}, {:put_task, parent}] ++ writes,
        entries: [entry],
        effects: base_effects ++ effects
      },
      state
    )
  end

  @doc "Collects post-open resume effects for active waiting Code Mode plans."
  @spec resume_effects(map()) :: [term()]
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

  @doc "Reconstructs missing child reducer projections and advances waiting plans during recovery."
  @spec reconcile(map(), integer(), [term()]) :: {[term()], map(), [term()]}
  def reconcile(state, now, pending_writes \\ []) do
    entries = Map.new(for {:append_entry, entry} <- pending_writes, do: {entry.id, entry})

    parents =
      state.tasks
      |> Map.values()
      |> Enum.filter(&(plan?(&1) and &1.status == "waiting"))
      |> Enum.sort_by(& &1.id)

    {writes_chunks_rev, next_state, effects_chunks_rev} =
      Enum.reduce(parents, {[], state, []}, fn parent, {writes_rev, acc, effects_rev} ->
        {parent, acc} = restore_results(parent, acc, entries)
        {next, acc, eff} = advance(parent, State.put_task(acc, parent), now)
        {[[{:put_task, parent} | next] | writes_rev], acc, [eff | effects_rev]}
      end)

    {
      writes_chunks_rev |> Enum.reverse() |> List.flatten(),
      next_state,
      effects_chunks_rev |> Enum.reverse() |> List.flatten()
    }
  end

  @doc "Returns all owned descendant operation task IDs for a Code Mode plan task."
  @spec descendants(Task.t() | map(), map()) :: [pos_integer()]
  def descendants(task, state) do
    Enum.flat_map(task.checkpoint["code_child_ids"] || [], fn id ->
      [id | descendants(state.tasks[id], state)]
    end)
  end

  @doc "Checks parent plan activity, `\"code\"` grant retention, and run budgets before child dispatch."
  @spec admission_error(Task.t(), map(), pos_integer()) ::
          :ok | {:error, String.t(), String.t()}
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
            :ok -> H.CodeMode.Binding.check(task, catalogue_scope(state, cid))
            {:exceeded, failure} -> {:error, "budget_exceeded", failure["message"]}
          end
      end
    else
      :ok
    end
  end

  defp prepare_plan(task, plan, state, snapshot) do
    now = System.system_time(:millisecond)
    cid = task.checkpoint["conversation_id"]

    {children, state} =
      plan["operations"]
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {operation, index}, acc ->
        {:ok, id, store} = Storage.mint_id(acc.store)
        {:ok, mod, defaults} = Catalogue.resolve(operation["function"], snapshot)

        {:ok, fingerprint} =
          Catalogue.fingerprint(operation["function"], snapshot)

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
              "code_contract" => fingerprint,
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

    batch(
      %{
        task_id: task.id,
        cid: cid,
        writes: writes ++ next_writes,
        entries: [],
        effects: effects
      },
      state
    )
  end

  defp child_agent_policy(state, cid, count) do
    agent = state.docs[cid]["agent"]
    granted = capabilities(state, cid)
    raw_budget = Map.get(agent, "budget") || %{}

    budget =
      case parent_owner_generation(state, cid) do
        nil ->
          raw_budget

        generation ->
          start_cost = generation.checkpoint["run_start_cost"] || 0.0

          spent =
            max(0.0, (state.docs[cid]["usage"]["cost"] || 0.0) - start_cost) +
              reserved_cost(state, budget_id(generation))

          if is_number(raw_budget["max_cost_usd"]),
            do: Map.put(raw_budget, "max_cost_usd", max(0.0, raw_budget["max_cost_usd"] - spent)),
            else: raw_budget
      end

    child_budget = %{
      "max_turns" => min(budget["max_turns"] || 8, 8),
      "max_elapsed_ms" => min(budget["max_elapsed_ms"] || 300_000, 300_000)
    }

    child_budget =
      if is_number(budget["max_cost_usd"]),
        do: Map.put(child_budget, "max_cost_usd", budget["max_cost_usd"] / max(count, 1)),
        else: child_budget

    %{
      "tools" =>
        Enum.filter(["read", "search_history"], fn name ->
          expected = if name == "read", do: H.Tools.Read, else: H.Tools.SearchHistory
          name in granted and state.tools[name] == expected
        end),
      "approval_policy" => agent["approval_policy"] || "never",
      "budget" => child_budget
    }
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

    {cancel_writes_rev, state} =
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

    cancel_writes = Enum.reverse(cancel_writes_rev)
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

  defp batch(
         %{task_id: tid, cid: cid, writes: writes, entries: entries, effects: effects},
         state
       ) do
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
end
