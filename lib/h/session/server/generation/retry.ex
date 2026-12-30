defmodule H.Session.Server.Generation.Retry do
  @moduledoc false

  alias H.{Document, Task}
  alias H.Session.Server.{ConversationEvents, StagedBatch, State}

  @max_retry_backoff_ms 60_000
  @wait_topic_regex ~r/\A[a-z0-9:._-]+\z/

  @spec mark_unaccounted_attempt(StagedBatch.t(), map(), pos_integer()) ::
          {StagedBatch.t(), map()}
  def mark_unaccounted_attempt(staged, state, cid) do
    {usage, ops} = Document.mark_unaccounted_attempt(state.docs[cid]["usage"])
    state = State.put_doc(state, cid, "usage", usage)
    event = Map.fetch!(staged.conv_events, cid)

    staged = %{
      staged
      | writes:
          staged.writes ++
            [{:put_doc, {:conversation, cid, "usage"}, Document.wrap("usage", usage)}],
        conv_events:
          Map.put(staged.conv_events, cid, %{
            event
            | doc_ops: Map.put(event.doc_ops, "usage", ops)
          })
    }

    {staged, state}
  end

  @spec valid_wait_topic?(term()) :: boolean()
  def valid_wait_topic?(topic) when is_binary(topic) do
    byte_size(topic) in 1..80 and Regex.match?(@wait_topic_regex, topic)
  end

  def valid_wait_topic?(_), do: false

  @spec valid_wait_error?(term()) :: boolean()
  def valid_wait_error?(%{wait: %{} = _wait}), do: true
  def valid_wait_error?(_), do: false

  @spec replay_inference?(map()) :: boolean()
  def replay_inference?(task), do: is_nil(task.checkpoint["dispatch_policy"])

  @spec retry_delay_ms(map(), pos_integer()) :: non_neg_integer()
  def retry_delay_ms(state, attempt) do
    min(state.retry_backoff_ms * Integer.pow(2, min(attempt - 1, 16)), @max_retry_backoff_ms)
  end

  @spec inference_config(map()) :: map()
  def inference_config(%{provider_mod: H.Provider.ReqLLM, provider_config: config}),
    do: H.Provider.ReqLLM.attempt_config(config)

  def inference_config(state), do: state.provider_config

  @spec stream_timeout_ms(map()) :: pos_integer()
  def stream_timeout_ms(%{receive_timeout: ms}) when is_integer(ms) and ms > 0, do: ms
  def stream_timeout_ms(_), do: 300_000

  @spec dispatch_policy(module(), map(), term()) :: map()
  def dispatch_policy(H.Provider.ReqLLM, config, model) do
    case H.Provider.ReqLLM.dispatch_limit(config, model || config[:model]) do
      nil ->
        %{}

      limit ->
        %{
          "dispatch_policy" => %{
            "version" => 1,
            "max_dispatches" => limit,
            "on_loss" => "interrupt"
          }
        }
    end
  end

  def dispatch_policy(_, _, _), do: %{}

  @spec schedule_inference_retry(map(), map(), integer()) ::
          {[H.Storage.write()], map(), non_neg_integer(), map()}
  def schedule_inference_retry(
        %{task: task, cid: cid, live: live, retry_count: retry_count} = params,
        state,
        now
      ) do
    error = Map.get(params, :error, %{})
    delay_ms = max(retry_delay_ms(state, retry_count), Map.get(error, :retry_after_ms, 0))
    until_ms = now + delay_ms

    retry = %{
      "attempt" => retry_count,
      "max_attempts" => state.retry_limit,
      "delay_ms" => delay_ms,
      "until" => until_ms,
      "status" => "waiting",
      "code" => to_string(Map.get(error, :code, "interrupted")),
      "message" =>
        H.Credentials.sanitize(
          to_string(Map.get(error, :message, "Inference interrupted; retrying"))
        )
    }

    sleeping_task =
      task
      |> Task.sleep_until(until_ms, "retry", now, %{
        "retry_count" => retry_count,
        "retry" => retry
      })
      |> clear_task_wait()

    next_live =
      case task.kind do
        "generation" ->
          Map.put(live, "generation", %{
            "message" => %{"thinking" => "", "text" => "", "tool_calls" => []},
            "retry" => retry
          })

        "compaction" ->
          comp_live =
            (Map.get(live, "compaction") || %{})
            |> Map.put("task_id", to_string(task.id))
            |> Map.put("kept_from_id", task.checkpoint["kept_from_id"])
            |> Map.put("status", "retrying")
            |> Map.delete("wait")
            |> Map.put("retry", retry)

          Map.put(live, "compaction", comp_live)
      end

    state =
      state
      |> State.put_task(sleeping_task)
      |> State.put_doc(cid, "live", next_live)

    writes = [
      {:put_task, sleeping_task},
      {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
    ]

    {writes, next_live, delay_ms, state}
  end

  @spec schedule_inference_wait(map(), map(), integer()) ::
          {[H.Storage.write()], map(), [term()], map()}
  def schedule_inference_wait(
        %{task: task, cid: cid, live: live, error: error},
        state,
        now
      ) do
    wait_spec = Map.get(error, :wait) || %{}

    delay_ms =
      case Map.get(error, :retry_after_ms) do
        ms when is_integer(ms) -> max(1_000, ms)
        _ -> 60_000
      end

    until_ms = now + delay_ms

    topic =
      case Map.get(wait_spec, :topic) do
        t when is_binary(t) -> if valid_wait_topic?(t), do: t, else: nil
        _ -> nil
      end

    code = sanitize_bounded_string(Map.get(error, :code), 80) || "waiting"
    title = sanitize_bounded_string(Map.get(wait_spec, :title), 120) || "Waiting to continue"

    message =
      sanitize_bounded_string(Map.get(error, :message), 500) ||
        "Temporarily waiting to continue."

    detail = sanitize_bounded_string(Map.get(wait_spec, :detail), 240)

    resumes_at =
      case Map.get(wait_spec, :resumes_at) do
        ts when is_integer(ts) and ts > 0 -> ts
        _ -> nil
      end

    wait_doc =
      %{
        "status" => "waiting",
        "code" => code,
        "title" => title,
        "message" => message,
        "until" => until_ms
      }
      |> maybe_put_string("detail", detail)
      |> maybe_put_int("resumes_at", resumes_at)

    wake =
      %{"until" => until_ms, "reason" => "wait"}
      |> maybe_put_string("topic", topic)

    base_checkpoint =
      (task.checkpoint || %{})
      |> Map.delete("attempt_id")
      |> Map.delete("retry")

    sleeping_task = %{
      task
      | status: "sleeping",
        wake: wake,
        checkpoint: Map.put(base_checkpoint, "wait", wait_doc),
        updated_at: now
    }

    next_live =
      case task.kind do
        "generation" ->
          Map.put(live || %{}, "generation", %{
            "message" => %{"thinking" => "", "text" => "", "tool_calls" => []},
            "wait" => wait_doc
          })

        "compaction" ->
          comp_live =
            (Map.get(live || %{}, "compaction") || %{})
            |> Map.put("task_id", to_string(task.id))
            |> Map.put("kept_from_id", task.checkpoint["kept_from_id"])
            |> Map.put("status", "waiting")
            |> Map.delete("retry")
            |> Map.put("wait", wait_doc)

          Map.put(live || %{}, "compaction", comp_live)
      end

    state =
      state
      |> State.put_task(sleeping_task)
      |> State.put_doc(cid, "live", next_live)

    writes = [
      {:put_task, sleeping_task},
      {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
    ]

    watch_effects = if topic, do: [{:watch_wait_signal, topic}], else: []
    effects = watch_effects ++ [{:arm_wake_timer, task.id, delay_ms}]
    {writes, next_live, effects, state}
  end

  @spec stage_wake(pos_integer(), map()) :: {:skip, map()} | {:batch, StagedBatch.t(), map()}
  def stage_wake(tid, state) do
    case Map.get(state.tasks, tid) do
      %{status: "sleeping", kind: kind} = task when kind in ["generation", "compaction"] ->
        now = System.system_time(:millisecond)
        {writes, conv_events, effects, state} = wake_sleeping_task(task, state, now)

        staged = %StagedBatch{
          raw_item: {:wake_task, tid},
          writes: writes,
          conv_events: conv_events,
          effects: effects
        }

        {:batch, staged, state}

      _ ->
        {:skip, state}
    end
  end

  @spec stage_wait_signal(term(), map()) ::
          {:skip, map()}
          | {:immediate, nil, nil, [term()], map()}
          | {:batch, StagedBatch.t(), map()}
  def stage_wait_signal(topic, state) when is_binary(topic) do
    waiting_tasks =
      state.tasks
      |> Map.values()
      |> Enum.filter(fn t ->
        t.status == "sleeping" and t.kind in ["generation", "compaction"] and
          get_in(t.wake, ["reason"]) == "wait" and
          get_in(t.wake, ["topic"]) == topic
      end)
      |> Enum.sort_by(& &1.id)

    if waiting_tasks == [] do
      {:immediate, nil, nil, [{:maybe_unwatch_wait_signal, topic}], state}
    else
      now = System.system_time(:millisecond)

      {writes, conv_events, effects, state} =
        Enum.reduce(waiting_tasks, {[], %{}, [], state}, fn task,
                                                            {acc_w, acc_ev, acc_eff, acc_st} ->
          {w, ev, eff, next_st} = wake_sleeping_task(task, acc_st, now)
          {acc_w ++ w, Map.merge(acc_ev, ev), acc_eff ++ eff, next_st}
        end)

      staged = %StagedBatch{
        raw_item: {:wait_signal, topic},
        writes: writes,
        conv_events: conv_events,
        effects: effects ++ [{:maybe_unwatch_wait_signal, topic}]
      }

      {:batch, staged, state}
    end
  end

  def stage_wait_signal(_topic, state), do: {:skip, state}

  @spec wait_unwatch_effect(map()) :: [term()]
  def wait_unwatch_effect(%{wake: %{"reason" => "wait", "topic" => topic}})
      when is_binary(topic),
      do: [{:maybe_unwatch_wait_signal, topic}]

  def wait_unwatch_effect(_task), do: []

  @spec mark_retry_running(map()) :: map()
  def mark_retry_running(activity) do
    case activity["retry"] do
      %{} = retry -> Map.put(activity, "retry", Map.put(retry, "status", "running"))
      _ -> Map.delete(activity, "retry")
    end
  end

  @spec mark_wait_running(map()) :: map()
  def mark_wait_running(activity) do
    case activity["wait"] do
      %{} = wait -> Map.put(activity, "wait", Map.put(wait, "status", "running"))
      _ -> Map.delete(activity, "wait")
    end
  end

  @spec inference_failure(map(), map(), map()) :: map()
  def inference_failure(error, task, state) do
    count = task.checkpoint["retry_count"] || 0

    {default_code, default_message} =
      if task.kind == "compaction",
        do: {"compaction_error", "Compaction failed"},
        else: {"model_error", "Model error"}

    message = H.Credentials.sanitize(to_string(Map.get(error, :message, default_message)))

    message =
      if error[:retryable] == true and count >= state.retry_limit do
        action =
          if task.kind == "compaction" and task.checkpoint["automatic"] != true,
            do: "retry /compact",
            else: "continue"

        guidance =
          if to_string(Map.get(error, :code, default_code)) in [
               "provider_timeout",
               "provider_transport_error",
               "provider_stream_interrupted",
               "codex_upstream_error",
               "http_408",
               "http_500",
               "http_502",
               "http_503",
               "http_504"
             ] do
            "Check network connectivity or provider status, then #{action}; history is preserved."
          else
            "Resolve the provider restriction, then #{action}; history is preserved."
          end

        message <> " Automatic retries exhausted (#{count}/#{state.retry_limit}). " <> guidance
      else
        message
      end

    %{
      "code" => to_string(Map.get(error, :code, default_code)),
      "message" => message,
      "retry_count" => count
    }
  end

  defp wake_sleeping_task(%{kind: "generation", id: tid} = gen_task, state, now) do
    cid = gen_task.checkpoint["conversation_id"]
    pending_task = %{gen_task | status: "pending", wake: nil, updated_at: now}

    generation =
      (get_in(state.docs, [cid, "live", "generation"]) || %{})
      |> Map.put("message", %{"thinking" => "", "text" => "", "tool_calls" => []})
      |> mark_retry_running()
      |> mark_wait_running()

    next_live = Map.put(state.docs[cid]["live"] || %{}, "generation", generation)

    state =
      state
      |> State.put_task(pending_task)
      |> State.put_doc(cid, "live", next_live)

    writes = [
      {:put_task, pending_task},
      {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
    ]

    conv_events = %{
      cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
    }

    effects =
      [{:cancel_wake_timer, tid}] ++
        wait_unwatch_effect(gen_task) ++ [{:spawn_generation, cid, tid}]

    {writes, conv_events, effects, state}
  end

  defp wake_sleeping_task(%{kind: "compaction", id: tid} = comp_task, state, now) do
    cid = comp_task.checkpoint["conversation_id"]
    pending_task = %{comp_task | status: "pending", wake: nil, updated_at: now}
    live = state.docs[cid]["live"] || %{}

    comp_live =
      (Map.get(live, "compaction") || %{})
      |> Map.put("task_id", to_string(comp_task.id))
      |> Map.put("kept_from_id", comp_task.checkpoint["kept_from_id"])
      |> Map.put("status", "pending")
      |> mark_retry_running()
      |> mark_wait_running()

    next_live = Map.put(live, "compaction", comp_live)

    state =
      state
      |> State.put_task(pending_task)
      |> State.put_doc(cid, "live", next_live)

    writes = [
      {:put_task, pending_task},
      {:put_doc, {:conversation, cid, "live"}, Document.wrap("live", next_live)}
    ]

    conv_events = %{
      cid => %ConversationEvents{doc_ops: %{"live" => [["replace", next_live]]}}
    }

    effects =
      [{:cancel_wake_timer, tid}] ++
        wait_unwatch_effect(comp_task) ++ [{:spawn_compaction, cid, tid}]

    {writes, conv_events, effects, state}
  end

  defp sanitize_bounded_string(nil, _max), do: nil

  defp sanitize_bounded_string(val, max_len) do
    val
    |> to_string()
    |> H.Credentials.sanitize()
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      str -> String.slice(str, 0, max_len)
    end
  end

  defp maybe_put_string(map, _key, nil), do: map
  defp maybe_put_string(map, key, val) when is_binary(val), do: Map.put(map, key, val)

  defp maybe_put_int(map, _key, nil), do: map
  defp maybe_put_int(map, key, val) when is_integer(val), do: Map.put(map, key, val)

  defp clear_task_wait(task), do: %{task | checkpoint: Map.delete(task.checkpoint, "wait")}
end
