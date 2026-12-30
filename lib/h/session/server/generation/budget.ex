defmodule H.Session.Server.Generation.Budget do
  @moduledoc false

  alias H.{Document, Storage, Task}
  alias H.Session.Server.{ConversationEvents, StagedBatch, State, Submissions}

  @spec check_run_budget(map(), pos_integer(), map(), integer(), keyword()) ::
          :ok | {:exceeded, map()}
  def check_run_budget(gen_task, cid, state, now, opts \\ []) do
    budget = get_in(state.docs, [cid, "agent", "budget"])

    if not is_map(budget) or map_size(budget) == 0 do
      :ok
    else
      turns = gen_task.checkpoint["turns"] || 1
      started_at = gen_task.checkpoint["run_started_at"] || gen_task.created_at || now
      elapsed_ms = max(0, now - started_at)
      current_cost = get_in(state.docs, [cid, "usage", "cost"]) || 0.0
      start_cost = gen_task.checkpoint["run_start_cost"] || 0.0

      run_cost =
        Float.round(
          max(0.0, current_cost * 1.0 - start_cost * 1.0) +
            H.Session.CodeMode.reserved_cost(state, H.Session.CodeMode.budget_id(gen_task)),
          8
        )

      max_turns = Map.get(budget, "max_turns")
      max_cost = Map.get(budget, "max_cost_usd")
      max_elapsed = Map.get(budget, "max_elapsed_ms")
      check_turns? = Keyword.get(opts, :check_turns?, true)

      exceeded_limit =
        cond do
          check_turns? and is_integer(max_turns) and turns >= max_turns ->
            "max_turns"

          is_number(max_cost) and run_cost >= max_cost ->
            "max_cost_usd"

          is_integer(max_elapsed) and elapsed_ms >= max_elapsed ->
            "max_elapsed_ms"

          true ->
            nil
        end

      if exceeded_limit do
        msg =
          case exceeded_limit do
            "max_turns" ->
              "Run paused: turn budget (#{turns}/#{max_turns}) reached. Send continue to resume."

            "max_cost_usd" ->
              "Run paused: recorded cost budget ($#{run_cost}/$#{max_cost}) reached. " <>
                "This is not a guaranteed monetary ceiling: unpriced or interrupted attempts may be missing. Send continue to resume."

            "max_elapsed_ms" ->
              "Run paused: time budget (#{elapsed_ms}ms/#{max_elapsed}ms) reached. Send continue to resume."
          end

        {:exceeded,
         %{
           "reason" => "budget_exceeded",
           "limit" => exceeded_limit,
           "message" => msg,
           "turns" => turns,
           "cost_usd" => run_cost,
           "elapsed_ms" => elapsed_ms
         }}
      else
        :ok
      end
    end
  end

  @spec stage_exceeded_tool_turn(map(), map(), integer()) :: {:batch, StagedBatch.t(), map()}
  def stage_exceeded_tool_turn(
        %{
          gen_task: gen_task,
          cid: cid,
          resp: resp,
          entry: entry,
          tool_calls: tool_calls,
          usage_writes: usage_writes,
          usage_ops: usage_ops,
          failure: failure
        },
        state,
        now
      ) do
    {synthetic_entries, state} =
      Enum.map_reduce(tool_calls, state, fn tc, acc_st ->
        {:ok, tr_id, next_store} = Storage.mint_id(acc_st.store)
        acc_st = %{acc_st | store: next_store}
        call_id = tc["id"] || "call_#{tr_id}"
        name = tc["name"]

        tr_data = %{
          "tool_call_id" => call_id,
          "name" => name,
          "content" => [%{"type" => "text", "text" => failure["message"]}],
          "details" => %{
            "budget_exceeded" => true,
            "limit" => failure["limit"]
          },
          "is_error" => true,
          "diagnostic" => "budget_exceeded"
        }

        tr_entry = State.build_entry(tr_id, cid, "tool_result", tr_data, now)
        acc_st = State.record_entry(acc_st, cid, tr_id)
        {tr_entry, acc_st}
      end)

    done_gen =
      Task.complete(
        gen_task,
        %{"status" => "unanswered", "reason" => "budget_exceeded"},
        now
      )

    sub_ids = gen_task.checkpoint["submission_ids"] || []

    {sub_writes, state} =
      Submissions.settle(sub_ids, :unanswered, "budget_exceeded", state, now)

    next_live =
      (state.docs[cid]["live"] || %{})
      |> Map.delete("run")
      |> Map.delete("generation")
      |> Map.delete("tools")
      |> Map.delete("approvals")
      |> Map.delete("workspace_wait")
      |> Map.put("run_failure", failure)

    state = State.put_task(state, done_gen)

    {promotion_writes, next_live, promotion_effects, state} =
      case Submissions.promote_queued_compaction(cid, state, now) do
        {:ok, writes, live, effects, state} -> {writes, live, effects, state}
        {:error, writes, state} -> {writes, next_live, [], state}
        :none -> {[], next_live, [], state}
      end

    state = State.put_doc(state, cid, "live", next_live)
    all_entries = [entry | synthetic_entries]

    writes =
      Enum.map(all_entries, &{:append_entry, &1}) ++
        usage_writes ++
        sub_writes ++
        [{:put_task, done_gen}] ++
        promotion_writes ++
        [{:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}]

    doc_ops =
      if usage_ops == [],
        do: %{"live" => [["replace", next_live]]},
        else: %{"live" => [["replace", next_live]], "usage" => usage_ops}

    staged = %StagedBatch{
      raw_item: {:worker_done, gen_task.id, :none, {:generation_result, {:ok, resp}}},
      writes: writes,
      conv_events: %{cid => %ConversationEvents{entries: all_entries, doc_ops: doc_ops}},
      effects: promotion_effects
    }

    {:batch, staged, state}
  end
end
