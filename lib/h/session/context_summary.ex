defmodule H.Session.ContextSummary do
  @moduledoc """
  Deterministic, bounded running context summary for a conversation.

  Captures the latest visible user/assistant message anchor and a compact
  Markdown paragraph summarizing the active goal, recent replies, and tool
  activity so clients opening long tool-heavy conversations can immediately
  restore orientation without scanning or transmitting the entire transcript.
  """

  @max_paragraph_chars 480
  @max_snippet_chars 180
  @max_recent_tools 6
  @doc_kind "summary"

  def doc_kind, do: @doc_kind

  @doc "Returns `true` if a raw or wired entry is a visible user or assistant prose message."
  def visible_message?(entry) when is_map(entry) do
    kind = Map.get(entry, :kind) || Map.get(entry, "kind")
    data = Map.get(entry, :data) || Map.get(entry, "data") || %{}

    case kind do
      "user" ->
        true

      "assistant" ->
        text = extract_text(data)
        String.trim(text) != "" or has_images?(data) or filtered_notice?(data)

      _ ->
        false
    end
  end

  def visible_message?(_), do: false

  @doc """
  Computes a bounded running context document from entries in ascending order
  (or from an existing summary + newly appended entries).
  """
  def build(entries, previous \\ nil) when is_list(entries) do
    base = normalize_previous(previous)

    state =
      Enum.reduce(entries, base, fn entry, acc ->
        update_state(acc, entry)
      end)

    to_doc(state)
  end

  @doc "Derives a compact summary directly from a list of entries when no stored doc exists."
  def from_entries(entries) when is_list(entries), do: build(entries, nil)

  @doc "Finds the most recent visible user/assistant message from a list of newest-first entries."
  def find_latest_visible(newest_first) when is_list(newest_first) do
    Enum.find(newest_first, &visible_message?/1)
  end

  defp normalize_previous(%{} = doc) do
    %{
      last_user: doc["last_user"],
      last_assistant: doc["last_assistant"],
      last_compaction: doc["last_compaction"],
      recent_tools: List.wrap(doc["recent_tools"]) |> Enum.take(@max_recent_tools),
      tool_calls_since_message: doc["tool_calls_since_message"] || 0,
      updated_at: doc["updated_at"]
    }
  end

  defp normalize_previous(_) do
    %{
      last_user: nil,
      last_assistant: nil,
      last_compaction: nil,
      recent_tools: [],
      tool_calls_since_message: 0,
      updated_at: nil
    }
  end

  defp update_state(acc, entry) do
    kind = Map.get(entry, :kind) || Map.get(entry, "kind")
    data = Map.get(entry, :data) || Map.get(entry, "data") || %{}
    id = entry_id_str(entry)
    created_at = Map.get(entry, :created_at) || Map.get(entry, "created_at")

    case kind do
      "user" ->
        text = compact_text(extract_text(data), @max_snippet_chars)

        if text != "" do
          %{
            acc
            | last_user: %{"entry_id" => id, "text" => text},
              tool_calls_since_message: 0,
              updated_at: created_at || acc.updated_at
          }
        else
          acc
        end

      "assistant" ->
        text = compact_text(extract_text(data), @max_snippet_chars)
        tools = extract_tool_names(data)

        acc =
          if tools != [] do
            recent =
              (tools ++ acc.recent_tools)
              |> Enum.uniq()
              |> Enum.take(@max_recent_tools)

            %{
              acc
              | recent_tools: recent,
                tool_calls_since_message: acc.tool_calls_since_message + length(tools),
                updated_at: created_at || acc.updated_at
            }
          else
            acc
          end

        if text != "" do
          %{
            acc
            | last_assistant: %{"entry_id" => id, "text" => text},
              tool_calls_since_message: 0,
              updated_at: created_at || acc.updated_at
          }
        else
          acc
        end

      "compaction" ->
        summary =
          compact_text(
            Map.get(data, "summary") || Map.get(data, :summary) || "",
            @max_snippet_chars
          )

        if summary != "" do
          %{acc | last_compaction: summary, updated_at: created_at || acc.updated_at}
        else
          acc
        end

      "tool_result" ->
        name = Map.get(data, "name") || Map.get(data, :name)

        if is_binary(name) and name != "" do
          recent = ([name] ++ acc.recent_tools) |> Enum.uniq() |> Enum.take(@max_recent_tools)
          %{acc | recent_tools: recent, updated_at: created_at || acc.updated_at}
        else
          acc
        end

      _ ->
        acc
    end
  end

  defp to_doc(state) do
    paragraph = render_paragraph(state)

    if paragraph == "" do
      %{}
    else
      %{
        "markdown" => paragraph,
        "last_user" => state.last_user,
        "last_assistant" => state.last_assistant,
        "last_compaction" => state.last_compaction,
        "recent_tools" => state.recent_tools,
        "tool_calls_since_message" => state.tool_calls_since_message,
        "updated_at" => state.updated_at
      }
    end
  end

  defp render_paragraph(state) do
    parts =
      []
      |> maybe_prepend(
        state.last_user && state.last_user["text"],
        fn text -> "**Current ask:** #{text}" end
      )
      |> maybe_prepend(
        state.last_assistant && state.last_assistant["text"],
        fn text -> "**Latest reply:** #{text}" end
      )
      |> maybe_prepend(
        if(is_nil(state.last_user) and is_nil(state.last_assistant), do: state.last_compaction),
        fn text -> "**Compacted context:** #{text}" end
      )
      |> maybe_prepend(
        state.recent_tools != [] and state.tool_calls_since_message > 0,
        fn _ ->
          tools = Enum.map_join(state.recent_tools, ", ", &"`#{&1}`")

          "**Recent work:** #{state.tool_calls_since_message} tool #{if state.tool_calls_since_message == 1, do: "step", else: "steps"} since last message (#{tools})."
        end
      )
      |> Enum.reverse()

    parts
    |> Enum.join(" ")
    |> truncate(@max_paragraph_chars)
  end

  defp maybe_prepend(list, nil, _fun), do: list
  defp maybe_prepend(list, false, _fun), do: list
  defp maybe_prepend(list, "", _fun), do: list
  defp maybe_prepend(list, value, fun), do: [fun.(value) | list]

  defp entry_id_str(entry) do
    case Map.get(entry, :id) || Map.get(entry, "id") do
      nil -> nil
      id -> to_string(id)
    end
  end

  defp extract_text(data) when is_map(data) do
    content = Map.get(data, "content") || Map.get(data, :content)

    cond do
      is_binary(content) ->
        content

      is_list(content) ->
        content
        |> Enum.flat_map(fn
          %{"type" => "text", "text" => t} when is_binary(t) -> [t]
          %{type: "text", text: t} when is_binary(t) -> [t]
          t when is_binary(t) -> [t]
          _ -> []
        end)
        |> Enum.join(" ")

      is_binary(Map.get(data, "text")) ->
        Map.get(data, "text")

      true ->
        ""
    end
  end

  defp extract_text(_), do: ""

  defp has_images?(data) when is_map(data) do
    content = Map.get(data, "content") || Map.get(data, :content)

    is_list(content) and
      Enum.any?(content, fn
        %{"type" => "image"} -> true
        %{type: "image"} -> true
        _ -> false
      end)
  end

  defp has_images?(_), do: false

  defp filtered_notice?(data) when is_map(data) do
    Map.get(data, "finish_reason") in ["content_filter", "refusal"] or
      Map.get(data, :finish_reason) in ["content_filter", "refusal"]
  end

  defp filtered_notice?(_), do: false

  defp extract_tool_names(data) when is_map(data) do
    calls = Map.get(data, "tool_calls") || Map.get(data, :tool_calls) || []

    for call <- List.wrap(calls),
        name = Map.get(call, "name") || Map.get(call, :name),
        is_binary(name) and name != "",
        do: name
  end

  defp extract_tool_names(_), do: []

  defp compact_text(raw, limit) when is_binary(raw) do
    raw
    |> String.replace(~r/```[\s\S]*?```/u, " [code] ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> truncate(limit)
  end

  defp compact_text(_, _), do: ""

  defp truncate(str, limit) do
    if String.length(str) <= limit do
      str
    else
      String.slice(str, 0, max(limit - 1, 1)) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end
end
