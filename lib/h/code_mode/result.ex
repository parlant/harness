defmodule H.CodeMode.Result do
  @moduledoc """
  Bounded public result projection for live JavaScript tool calls.

  Only public text blocks and explicitly typed per-function fields enter the
  sandbox. Private details, reasoning blocks, runtime terms and image bytes are
  not copied. This is field projection, not secret detection in public tool text.
  Reads retain formatted text, including line numbers and truncation notices.
  Extension results expose public content with a null structured value.

  Results are limited to 32768 bytes. Oversized results retain error metadata,
  replace content with an explicit notice and set `value` to null. The historical
  `from_entry/2` projection supports reading existing transcripts, not execution
  or recovery of old plans. Live calls have no task or entry identifiers.
  """

  alias H.Schema

  @max_bytes 32_768
  @safe_integer 9_007_199_254_740_991
  @notice "Tool result truncated for JavaScript; narrow the request."
  @image_notice "Image bytes are not available in JavaScript."

  @read_fields [
    path: :text,
    start_line: :integer,
    lines_read: :integer,
    has_more: :boolean,
    truncated_by_bytes: :boolean,
    mime_type: :text,
    bytes: :integer
  ]
  @bash_fields [
    exit_code: :integer,
    truncated: :boolean,
    skipped_bytes: :integer,
    full_output_path: :text,
    sanitized: :boolean,
    reason: :text
  ]
  @agent_fields [
    status: :text,
    child_session_id: :id,
    session_id: :id,
    conversation_id: :id,
    request_id: :id
  ]

  @doc "Projects public tool output into a bounded live result, without durable inner-call identity."
  @spec from_output(String.t(), map()) :: map()
  def from_output(function, output) do
    from_entry(%{checkpoint: %{"function" => function}}, %{data: output})
    |> Map.drop(["task_id", "entry_id", "label"])
  end

  @doc "Projects a historical child task and its committed entry to a string-keyed result."
  @spec from_entry(map(), H.Entry.t() | map()) :: map()
  def from_entry(child_task, entry) when is_map(child_task) and is_map(entry) do
    checkpoint = plain_map(Schema.get_field(child_task, :checkpoint))
    data = plain_map(Schema.get_field(entry, :data))
    details = plain_map(Schema.get_field(data, :details))
    function = metadata_text(Schema.get_field(checkpoint, :function), 128)

    base = %{
      "task_id" => identifier(Schema.get_field(child_task, :id)),
      "entry_id" => identifier(Schema.get_field(entry, :id)),
      "function" => function,
      "label" => metadata_text(Schema.get_field(checkpoint, :label), 160),
      "is_error" => Schema.get_field(data, :is_error) == true,
      "diagnostic" => metadata_text(Schema.get_field(data, :diagnostic), 1024)
    }

    case content(Schema.get_field(data, :content, []), [], false, 0) do
      {:ok, blocks, omitted?} ->
        value = value(function, details, text(blocks))
        truncated? = omitted? or source_truncated?(function, details)

        base
        |> Map.merge(%{"content" => blocks, "value" => value, "truncated" => truncated?})
        |> bound_result(base)

      :oversized ->
        truncated(base)
    end
  end

  defp value("history.search", details, _text) do
    details
    |> project(query: :text, count: :integer)
    |> Map.put("matches", matches(Schema.get_field(details, :matches, []), [], 0))
  end

  defp value("fs.read", details, text),
    do: %{"content" => text, "metadata" => project(details, @read_fields)}

  defp value("exec.bash", details, text),
    do: Map.put(project(details, @bash_fields), "content", text)

  defp value(function, details, text)
       when function in ["agents.wait", "agents.start", "agents.await"],
       do: Map.put(project(details, @agent_fields), "answer", text)

  defp value("fs.write", details, _text), do: project(details, path: :text, bytes: :integer)

  defp value("fs.edit", details, _text),
    do: project(details, path: :text, edits_applied: :integer, index: :integer)

  defp value("signals.wait", details, _text),
    do: project(details, topic: :text, signal_id: :id, request_id: :id, timed_out: :boolean)

  defp value("workspace." <> op, details, _text)
       when op in ["get", "open_pane", "close_pane", "arrange"] do
    details
    |> project(
      active_pane_id: :text,
      preset_id: :text,
      open_count: :integer,
      floating_count: :integer
    )
    |> Map.put("pane_ids", pane_ids(Schema.get_field(details, :pane_ids, []), [], 0))
    |> Map.put("panes", pane_summaries(Schema.get_field(details, :panes, []), [], 0))
  end

  defp value(_, _, _), do: nil

  defp project(details, fields) do
    Enum.reduce(fields, %{}, fn {field, type}, acc ->
      case Schema.fetch_field(details, field) do
        {:ok, value} -> Map.put(acc, Atom.to_string(field), scalar(value, type))
        :error -> acc
      end
    end)
  end

  defp matches([], acc, _), do: Enum.reverse(acc)
  defp matches([_ | _], _, count) when count >= 100, do: :oversized

  defp matches([match | rest], acc, count) when is_map(match) and not is_struct(match) do
    projected = project(match, id: :id, kind: :text, snippet: :text)
    matches(rest, [projected | acc], count + 1)
  end

  defp matches(_, _, _), do: :oversized

  defp pane_ids([], acc, _count), do: Enum.reverse(acc)
  defp pane_ids([_ | _], _acc, count) when count >= 16, do: :oversized

  defp pane_ids([id | rest], acc, count) do
    case identifier(id) do
      nil -> pane_ids(rest, acc, count + 1)
      clean -> pane_ids(rest, [clean | acc], count + 1)
    end
  end

  defp pane_ids(_, _, _), do: :oversized

  defp pane_summaries([], acc, _count), do: Enum.reverse(acc)
  defp pane_summaries([_ | _], _acc, count) when count >= 16, do: :oversized

  defp pane_summaries([pane | rest], acc, count) when is_map(pane) and not is_struct(pane) do
    projected = project(pane, id: :id, kind: :text, title: :text, floating: :boolean)
    pane_summaries(rest, [projected | acc], count + 1)
  end

  defp pane_summaries(_, _, _), do: :oversized

  defp content([], acc, omitted?, _), do: {:ok, Enum.reverse(acc), omitted?}
  defp content([_ | _], _, _, count) when count >= 256, do: :oversized

  defp content([block | rest], acc, omitted?, count)
       when is_map(block) and not is_struct(block) do
    case Schema.get_field(block, :type) do
      "text" ->
        case scalar(Schema.get_field(block, :text), :text) do
          :oversized -> :oversized
          nil -> content(rest, acc, true, count + 1)
          text -> content(rest, [%{"type" => "text", "text" => text} | acc], omitted?, count + 1)
        end

      "image" ->
        content(rest, [%{"type" => "text", "text" => @image_notice} | acc], true, count + 1)

      _ ->
        content(rest, acc, true, count + 1)
    end
  end

  defp content(_, _, _, _), do: :oversized

  defp text(blocks) do
    if Enum.reduce(blocks, 0, fn block, size -> size + byte_size(block["text"]) + 1 end) <=
         @max_bytes,
       do: Enum.map_join(blocks, "\n", & &1["text"]),
       else: :oversized
  end

  defp source_truncated?("fs.read", details),
    do:
      Schema.get_field(details, :has_more) == true or
        Schema.get_field(details, :truncated_by_bytes) == true

  defp source_truncated?("exec.bash", details), do: Schema.get_field(details, :truncated) == true
  defp source_truncated?(_, _), do: false

  defp scalar(value, :text) when is_binary(value) and byte_size(value) > @max_bytes,
    do: :oversized

  defp scalar(value, :text) when is_binary(value), do: if(String.valid?(value), do: value)
  defp scalar(value, :id), do: identifier(value)
  defp scalar(value, :boolean) when is_boolean(value), do: value
  defp scalar(value, :integer) when is_integer(value) and abs(value) <= @safe_integer, do: value
  defp scalar(_, _), do: nil

  defp identifier(value)
       when is_integer(value) and value >= 0 and value <= 18_446_744_073_709_551_615,
       do: Integer.to_string(value)

  defp identifier(value), do: metadata_text(value, 128)

  defp metadata_text(value, max) when is_binary(value) and byte_size(value) <= max,
    do: if(String.valid?(value), do: value)

  defp metadata_text(_, _), do: nil

  defp plain_map(value) when is_map(value) and not is_struct(value), do: value
  defp plain_map(_), do: %{}

  # Only projected, finite, fixed-depth values reach this walk; unknown source
  # maps are never traversed or encoded. Stop before serializing oversized text.
  defp bound_result(result, base) do
    case json_size(result, @max_bytes) do
      {:ok, _remaining} -> result
      :oversized -> truncated(base)
    end
  end

  defp json_size(_, remaining) when remaining < 0, do: :oversized
  defp json_size(:oversized, _), do: :oversized

  defp json_size(value, remaining) when is_map(value) do
    budget = remaining - 2 - max(map_size(value) - 1, 0)

    Enum.reduce_while(value, {:ok, budget}, fn {key, value}, {:ok, budget} ->
      with {:ok, budget} <- json_size(key, budget),
           {:ok, budget} <- json_size(value, budget - 1) do
        {:cont, {:ok, budget}}
      else
        :oversized -> {:halt, :oversized}
      end
    end)
    |> finish_container()
  end

  defp json_size(value, remaining) when is_list(value) do
    budget = remaining - 2 - max(length(value) - 1, 0)

    Enum.reduce_while(value, {:ok, budget}, fn item, {:ok, budget} ->
      case json_size(item, budget) do
        {:ok, budget} -> {:cont, {:ok, budget}}
        :oversized -> {:halt, :oversized}
      end
    end)
    |> finish_container()
  end

  defp json_size(value, remaining) do
    size = byte_size(JSON.encode!(value))
    if size <= remaining, do: {:ok, remaining - size}, else: :oversized
  end

  defp finish_container({:ok, remaining}) when remaining >= 0, do: {:ok, remaining}
  defp finish_container(_), do: :oversized

  defp truncated(base) do
    Map.merge(base, %{
      "content" => [%{"type" => "text", "text" => @notice}],
      "value" => nil,
      "truncated" => true
    })
  end
end
