defmodule HWeb.SubagentCards do
  @moduledoc "Compact transcript projection for subagent calls and their subsessions."

  @doc "Returns `true` when `call` is a `subagent` tool call that spawns or coordinates a child."
  @spec card_call?(map()) :: boolean()
  def card_call?(%{"name" => "subagent"} = call) do
    args = call["arguments"] || call["args"] || call["input"]
    not (is_map(args) and args["mode"] == "models")
  end

  def card_call?(_), do: false

  @doc "Returns `true` when a live tool slot belongs to a subagent card rather than a model-list call."
  @spec card_slot?(map()) :: boolean()
  def card_slot?(%{"name" => "subagent"} = slot) do
    args = slot["arguments"] || slot["args"] || slot["input"]
    slot["mode"] != "models" and not (is_map(args) and args["mode"] == "models")
  end

  def card_slot?(_), do: false

  @doc "Extracts `{call, index}` pairs for child-spawning/coordinating `subagent` tool calls."
  @spec calls(map()) :: [{map(), non_neg_integer()}]
  def calls(%{"kind" => "assistant", "data" => data}) do
    for {call, index} <- Enum.with_index(List.wrap(data["tool_calls"])),
        card_call?(call),
        do: {call, index}
  end

  def calls(_), do: []

  @doc "Returns `true` when `entry` is a child-spawning/coordinating `subagent` tool result."
  @spec result?(map()) :: boolean()
  def result?(%{"kind" => "tool_result", "data" => data}) when is_map(data) do
    details = data["details"]

    (data["tool_name"] || data["name"]) == "subagent" and
      not (is_map(details) and details["mode"] == "models")
  end

  def result?(_), do: false

  @doc "Builds a subagent invocation event from an assistant tool call."
  @spec call_event(String.t(), map(), non_neg_integer()) :: map()
  def call_event(entry_id, call, index) do
    args = call["arguments"] || call["args"] || call["input"]
    args = if is_map(args), do: args, else: %{}
    child_id = present(args["session_id"])

    %{
      id: "subagent-call-#{entry_id}-#{index}",
      entry_id: entry_id,
      call_id: call["id"],
      child_id: child_id,
      model: if(is_nil(child_id), do: present(args["model"])),
      thinking: if(is_nil(child_id), do: present(args["thinking"])),
      title: present(args["title"]),
      prompt: present(args["prompt"]),
      status: nil
    }
  end

  @doc "Builds a subagent completion event from a `subagent` tool result entry."
  @spec result_event(map(), map()) :: map()
  def result_event(%{"id" => id, "data" => data}, previous_slots) do
    details = if is_map(data["details"]), do: data["details"], else: %{}
    call_id = data["tool_call_id"]

    %{
      id: "subagent-result-#{id}",
      entry_id: id,
      call_id: call_id,
      child_id:
        present(details["child_session_id"]) ||
          present(data["child_session_id"]) ||
          get_in(previous_slots, [call_id, :child_id]),
      title: present(details["title"]),
      model: present(details["model"]),
      thinking: present(details["thinking"]),
      prompt: present(details["prompt"]),
      status:
        cond do
          details["aborted"] == true or details["status"] == "aborted" -> "aborted"
          data["is_error"] == true or data["error"] != nil -> "failed"
          true -> present(details["status"]) || "done"
        end
    }
  end

  @doc "Extracts active `subagent` slot metadata keyed by `call_id` from a `live` document."
  @spec slots(term()) :: %{optional(String.t()) => map()}
  def slots(%{"tools" => tools}) when is_map(tools), do: subagent_slots(tools)

  def slots(%{"tools" => tools}) when is_list(tools) do
    subagent_slots(for(%{"id" => id} = slot <- tools, do: {id, slot}))
  end

  def slots(_), do: %{}

  @doc "Pairs invocations in entry order, then consolidates them by child session."
  @spec project([map()], map()) :: %{optional(String.t()) => map()}
  def project(events, slots) do
    # Match results to pending calls in order: providers can reuse a call ID
    # in a later round.
    {pending, pairs, matched_results} =
      Enum.reduce(events, {%{}, %{}, MapSet.new()}, fn event, {pending, pairs, matched} ->
        case event do
          %{status: nil, call_id: id} when is_binary(id) ->
            {Map.put(pending, id, event.id), pairs, matched}

          %{status: status, call_id: id} when not is_nil(status) ->
            case Map.pop(pending, id) do
              {nil, _} -> {pending, pairs, matched}
              {call, next} -> {next, Map.put(pairs, call, event), MapSet.put(matched, event.id)}
            end

          _ ->
            {pending, pairs, matched}
        end
      end)

    events
    |> Enum.reject(&MapSet.member?(matched_results, &1.id))
    |> Enum.reduce(%{}, fn event, cards ->
      result = pairs[event.id]
      slot = if pending[event.call_id] == event.id, do: slots[event.call_id]

      card = %{
        id: event.id,
        entry_id: (result && result.entry_id) || event.entry_id,
        child_id: (result && result.child_id) || (slot && slot.child_id) || event.child_id,
        title: event.title || (result && result.title),
        model: (slot && slot.model) || (result && result.model) || event.model,
        thinking: (slot && slot.thinking) || (result && result.thinking) || event.thinking,
        prompt: event.prompt || (result && result.prompt),
        active_task_id:
          if(slot && slot.status in ["pending", "running", "sleeping", "retrying", "waiting"],
            do: slot.task_id
          ),
        status:
          (result && result.status) || event.status || (slot && slot.status) || "interrupted"
      }

      key = card.child_id || card.id

      Map.update(cards, key, card, fn first ->
        %{
          first
          | title: first.title || card.title,
            model: card.model || first.model,
            thinking: card.thinking || first.thinking,
            prompt: first.prompt || card.prompt,
            status: card.status,
            active_task_id: card.active_task_id
        }
      end)
    end)
    |> Map.new(fn {_, card} -> {card.id, %{"id" => card.id, "subagent" => card}} end)
  end

  defp subagent_slots(tools) do
    for {id, slot} <- tools, is_binary(id), card_slot?(slot), into: %{} do
      {id,
       %{
         child_id: present(slot["child_session_id"]),
         model: present(slot["model"]),
         thinking: present(slot["thinking"]),
         status: present(slot["status"]),
         task_id: present(slot["task_id"])
       }}
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) != "", do: value
  end

  defp present(_), do: nil
end
