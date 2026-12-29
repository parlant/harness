defmodule H.Session.CodeMode do
  @moduledoc """
  Runtime-only Code Mode scope and historical plan projections.

  Only the outer unsafe invocation and its child cancellation identities are
  persisted, never inner calls or continuations. Legacy plans are interrupted on
  open; no child operation or reducer is ever resumed.
  """

  alias H.{Task, Tool}
  alias H.Session.Server.{State, Tools}

  @doc "Filters exposure without changing the underlying authorization grants."
  @spec offered_specs([map()], String.t() | nil, keyword()) :: [map()]
  def offered_specs(specs, harness_id, opts \\ [])

  def offered_specs(specs, harness_id, opts)
      when harness_id in ["code_mode", "editor_code_mode"] do
    scope = Keyword.get(opts, :code_mode_scope, %{capabilities: [], tools: %{}})

    names = Map.get(scope, :capabilities, [])

    if "code" in names and "discover" in names do
      deferred = H.CodeMode.Binding.names(scope)

      hidden =
        if Keyword.get(opts, :code_mode_exposure, :on) == :only,
          do: deferred -- ["subagent", "wait_signal"],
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
    do: %{
      capabilities: capabilities(state, cid),
      tools: state.tools
    }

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

  @doc "Builds runtime-only capability and runner context for an outer worker."
  @spec worker_context(Task.t() | map(), map(), pos_integer()) :: map()
  def worker_context(_task, state, cid) do
    %{
      code_mode_capabilities: catalogue_scope(state, cid).capabilities,
      code_mode_tools: state.tools,
      code_mode_runtime: Map.get(state, :code_mode_runtime, [])
    }
  end

  @doc "Returns the stable run-scoped budget identifier across auto-compaction."
  @spec budget_id(Task.t() | map()) :: pos_integer()
  def budget_id(generation), do: generation.checkpoint["run_budget_id"] || generation.id

  @doc "Retains historical child cost reservations without dispatching child work."
  @spec reserved_cost(map(), pos_integer()) :: float()
  def reserved_cost(state, generation_id) do
    Enum.reduce(state.tasks, 0.0, fn {_id, task}, total ->
      if task.checkpoint["code_budget_generation"] == generation_id,
        do: total + (task.checkpoint["code_reserved_cost"] || 0.0),
        else: total
    end)
  end

  @doc "Rejects legacy durable plan work rather than executing compatibility effects."
  @spec admission_error(Task.t(), map(), pos_integer()) :: :ok | {:error, String.t(), String.t()}
  def admission_error(task, _state, _cid) do
    if legacy?(task),
      do:
        {:error, "interrupted",
         "Durable Code Mode plans are no longer executable. Submit new live code."},
      else: :ok
  end

  @doc "Interrupts every unfinished legacy plan task before normal recovery."
  @spec interrupt_legacy(map(), integer()) :: {[term()], map()}
  def interrupt_legacy(state, now) do
    state.tasks
    |> Map.values()
    |> Enum.filter(&(legacy?(&1) and &1.status != "terminal"))
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.reduce({[], state}, fn task, {writes, acc} ->
      unsafe = put_in(task.checkpoint["replay"], "unsafe")
      {next, acc} = Tools.recover_unclean_tool_call(unsafe, State.put_task(acc, unsafe), now)
      cid = task.checkpoint["conversation_id"]
      live = H.Session.Server.Tools.Approval.clear_approval_entry(acc.docs[cid]["live"], task.id)
      live = Map.delete(live, "workspace_wait")
      acc = State.put_doc(acc, cid, "live", live)
      next = next ++ [{:put_doc, {:conversation, cid, "live"}, H.Document.wrap("live", live)}]
      {writes ++ next, acc}
    end)
  end

  @doc "Identifies historical durable Code Mode tasks."
  @spec legacy?(Task.t() | map()) :: boolean()
  def legacy?(task), do: child?(task) or plan?(task) or task.checkpoint["phase"] == "code_reduce"

  @doc "Returns historical descendant task IDs for cancellation only."
  @spec descendants(Task.t() | map(), map()) :: [pos_integer()]
  def descendants(task, state) do
    Enum.flat_map(task.checkpoint["code_child_ids"] || [], fn id ->
      case state.tasks[id] do
        nil -> []
        child -> [id | descendants(child, state)]
      end
    end)
  end
end
