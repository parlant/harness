defmodule H.Context do
  @moduledoc """
  Pure context reducer projecting visible transcript entries, agent settings,
  and tool descriptors into a provider-neutral request map and `ReqLLM` structs.
  """

  alias H.Schema

  @interrupted_tool_text "Tool call interrupted by conversation fork."
  @pi_historical_messages ~w(custom hookMessage branchSummary compactionSummary)

  @type tool_descriptor :: %{
          required(:name) => String.t(),
          optional(:description) => String.t(),
          optional(:parameters_schema) => map() | keyword()
        }

  @type request_map :: %{
          model: term(),
          thinking: term(),
          max_tokens: pos_integer() | nil,
          messages: [map()],
          tools: [map()]
        }

  @doc """
  Builds a provider-neutral request map from visible entries, `agent` config,
  and offered `tool_specs`.
  """
  @spec build_request([map()], map(), [map()], keyword()) :: request_map()
  def build_request(entries, agent, tool_specs \\ [], opts \\ [])
      when is_list(entries) and is_map(agent) and is_list(tool_specs) do
    {seed_messages, active_entries} = apply_head_cut(entries)

    transcript_messages =
      active_entries
      |> Enum.reject(&aborted_assistant?/1)
      |> Enum.flat_map(&project_entry/1)
      |> do_inject_tool_results([])

    tools = select_tools(agent, tool_specs)

    cwd = if Enum.any?(tools, &(&1.name in ~w(bash edit read write subagent))), do: opts[:cwd]

    messages =
      leading_system_messages(agent, cwd) ++
        seed_messages ++
        transcript_messages

    %{
      model: Schema.get_field(agent, :model, nil, prefer: :atom),
      thinking: Schema.get_field(agent, :thinking, nil, prefer: :atom),
      max_tokens: Schema.get_field(agent, :max_tokens, nil, prefer: :atom),
      messages: messages,
      tools: tools
    }
  end

  @doc """
  Converts a provider-neutral `request_map` into `{%ReqLLM.Context{}, [%ReqLLM.Tool{}]}`.
  """
  @spec to_req_llm(map()) :: {ReqLLM.Context.t(), [ReqLLM.Tool.t()]}
  defdelegate to_req_llm(request_map), to: H.Context.ReqLLM

  @doc false
  @spec aborted_assistant?(map()) :: boolean()
  def aborted_assistant?(entry) do
    data = entry_data(entry)

    entry_kind(entry) == "assistant" and
      (Schema.get_field(data, :aborted, nil, prefer: :atom) == true or
         empty_assistant_data?(data) or
         (pi_assistant?(data) and
            Schema.get_field(data, :finish_reason, nil, prefer: :atom) in ["aborted", "error"]))
  end

  # Bookkeeping records can occur between a call and its result. They and
  # system-like roles imported from old pi logs are not live H instructions.
  @doc false
  @spec pi_transcript_only?(term()) :: boolean()
  def pi_transcript_only?(%{"source_data" => %{"type" => type}, "text" => "pi: " <> type}),
    do: true

  def pi_transcript_only?(%{"text" => "pi: custom extension state omitted", "custom_type" => _}),
    do: true

  def pi_transcript_only?(%{"archive_fragment" => fragment}) when is_integer(fragment), do: true

  def pi_transcript_only?(%{"role" => role}) when role not in @pi_historical_messages, do: true

  def pi_transcript_only?(_), do: false

  # Head cut: compaction / reset

  defp apply_head_cut(entries) do
    case find_last_head_marker(entries) do
      nil ->
        {[], entries}

      {marker, marker_idx} ->
        kind = entry_kind(marker)
        data = entry_data(marker)

        case kind do
          "compaction" ->
            seed =
              seed_message(
                Schema.get_field(data, :summary, nil, prefer: :atom) ||
                  Schema.get_field(data, :text, nil, prefer: :atom)
              )

            kept_from_id = Schema.get_field(data, :kept_from_id, nil, prefer: :atom)

            kept =
              entries
              |> Enum.with_index()
              |> Enum.filter(fn {entry, idx} ->
                entry_kind(entry) not in ["compaction", "reset"] and
                  (idx > marker_idx or
                     (is_integer(kept_from_id) and entry_id(entry) >= kept_from_id))
              end)
              |> Enum.map(&elem(&1, 0))

            {seed, kept}

          "reset" ->
            seed =
              seed_message(
                Enum.find_value(
                  [:handoff, :note, :text, :summary],
                  &Schema.get_field(data, &1, nil, prefer: :atom)
                )
              )

            rest = Enum.drop(entries, marker_idx + 1)
            {seed, rest}
        end
    end
  end

  defp find_last_head_marker(entries) do
    entries
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find(fn {entry, _idx} -> entry_kind(entry) in ["compaction", "reset"] end)
  end

  defp seed_message(nil), do: []
  defp seed_message(""), do: []

  defp seed_message(text) when is_binary(text) do
    [%{role: "user", content: [%{type: "text", text: text}]}]
  end

  defp seed_message(blocks) when is_list(blocks) do
    case normalize_blocks(blocks) do
      [] -> []
      normalized -> [%{role: "user", content: normalized}]
    end
  end

  defp seed_message(_other), do: []

  # Leading system baseline

  defp leading_system_messages(agent, cwd) do
    system_prompt = Schema.get_field(agent, :system_prompt, nil, prefer: :atom)
    instructions = Schema.get_field(agent, :instructions, nil, prefer: :atom)

    workspace_note = if is_binary(cwd), do: "Session workspace: #{inspect(cwd)}"

    parts =
      [system_prompt, instructions, workspace_note]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))

    case parts do
      [] -> []
      _ -> [%{role: "system", content: [%{type: "text", text: Enum.join(parts, "\n\n")}]}]
    end
  end

  # Entry projection

  defp empty_assistant_data?(data) do
    tool_calls =
      data
      |> Schema.get_field(:tool_calls, [], prefer: :atom)
      |> normalize_tool_calls()

    tool_calls == [] and empty_assistant_blocks?(extract_content_blocks(data))
  end

  defp pi_assistant?(data) do
    Schema.get_field(data, :role, nil, prefer: :atom) == "assistant" and
      is_binary(Schema.get_field(data, :api, nil, prefer: :atom))
  end

  defp empty_assistant_blocks?(blocks) when is_list(blocks) do
    Enum.all?(blocks, fn
      %{type: "thinking"} -> true
      %{type: "text", text: text} when is_binary(text) -> String.trim(text) == ""
      _ -> false
    end)
  end

  defp project_entry(entry) do
    kind = entry_kind(entry)
    data = entry_data(entry)

    case kind do
      "user" ->
        [%{role: "user", content: extract_content_blocks(data)} |> maybe_put_meta(data)]

      "system" ->
        project_system_entry(data)

      "assistant" ->
        tool_calls =
          data
          |> Schema.get_field(:tool_calls, [], prefer: :atom)
          |> normalize_tool_calls()

        msg =
          %{
            role: "assistant",
            content: extract_content_blocks(data),
            tool_calls: tool_calls
          }
          |> maybe_put_field(
            :provider_meta,
            Schema.get_field(data, :provider_meta, nil, prefer: :atom)
          )
          |> maybe_put_field(
            :reasoning_details,
            Schema.get_field(data, :reasoning_details, nil, prefer: :atom)
          )
          |> maybe_put_meta(data)

        if tool_calls == [] and empty_assistant_blocks?(msg.content) do
          []
        else
          [msg]
        end

      "tool_result" ->
        call_id = Schema.get_field(data, :tool_call_id, nil, prefer: :atom)
        name = Schema.get_field(data, :name, nil, prefer: :atom)
        is_error = Schema.get_field(data, :is_error, false, prefer: :atom) == true

        msg =
          %{
            role: "tool",
            tool_call_id: call_id,
            name: name,
            is_error: is_error,
            content: extract_tool_result_blocks(data)
          }
          |> maybe_put_meta(data)

        [msg]

      "user_shell" ->
        if Schema.get_field(data, :include_in_context, nil, prefer: :atom) == true do
          text = format_user_shell_text(data)
          [%{role: "user", content: [%{type: "text", text: text}]} |> maybe_put_meta(data)]
        else
          []
        end

      _other ->
        []
    end
  end

  defp project_system_entry(data) do
    cond do
      pi_transcript_only?(data) ->
        []

      pi_system_context?(data) ->
        # Pi supplies custom messages and branch summaries as historical user
        # context. In Codex, system messages would become live instructions.
        case extract_content_blocks(data) do
          [] -> []
          blocks -> [%{role: "user", content: blocks}]
        end

      true ->
        [%{role: "system", content: extract_content_blocks(data)} |> maybe_put_meta(data)]
    end
  end

  defp pi_system_context?(%{"source_data" => %{"type" => "branch_summary"}}), do: true
  defp pi_system_context?(%{"custom_type" => _, "content" => _}), do: true

  defp pi_system_context?(%{"role" => role}) when role in @pi_historical_messages,
    do: true

  defp pi_system_context?(_), do: false

  defp format_user_shell_text(data) do
    command = Schema.get_field(data, :command, nil, prefer: :atom) || ""
    output = Schema.get_field(data, :output, nil, prefer: :atom)
    cancelled? = Schema.get_field(data, :cancelled, false, prefer: :atom) == true
    exit_code = Schema.get_field(data, :exit_code, nil, prefer: :atom)
    truncated? = Schema.get_field(data, :truncated, false, prefer: :atom) == true
    skipped_bytes = Schema.get_field(data, :skipped_bytes, nil, prefer: :atom)
    full_output_path = Schema.get_field(data, :full_output_path, nil, prefer: :atom)
    diagnostic = Schema.get_field(data, :diagnostic, nil, prefer: :atom)

    body =
      if is_binary(output) and output != "" do
        "```\n#{output}\n```"
      else
        "(no output)"
      end

    status_note =
      cond do
        cancelled? ->
          "\n\n(command cancelled)"

        diagnostic == "interrupted" ->
          "\n\n(command interrupted)"

        diagnostic == "timeout" ->
          "\n\n(command timed out)"

        is_integer(exit_code) and exit_code != 0 ->
          "\n\nCommand exited with code #{exit_code}"

        is_binary(diagnostic) and diagnostic != "" and diagnostic != "exit_code" ->
          "\n\n(command failed: #{diagnostic})"

        true ->
          ""
      end

    trunc_note =
      cond do
        truncated? and is_binary(full_output_path) and full_output_path != "" and
          is_integer(skipped_bytes) and skipped_bytes > 0 ->
          "\n\n[Output truncated: #{skipped_bytes} bytes omitted. Full output: #{full_output_path}]"

        truncated? and is_binary(full_output_path) and full_output_path != "" ->
          "\n\n[Output truncated. Full output: #{full_output_path}]"

        truncated? ->
          "\n\n[Output truncated]"

        true ->
          ""
      end

    "Ran `#{command}`\n" <> body <> status_note <> trunc_note
  end

  defp extract_content_blocks(data) do
    case Schema.get_field(data, :content, nil, prefer: :atom) do
      blocks when is_list(blocks) ->
        normalize_blocks(blocks)

      text when is_binary(text) and text != "" ->
        [%{type: "text", text: text}]

      _ ->
        case Schema.get_field(data, :text, nil, prefer: :atom) do
          text when is_binary(text) and text != "" -> [%{type: "text", text: text}]
          _ -> []
        end
    end
  end

  defp extract_tool_result_blocks(data) do
    case Schema.get_field(data, :content, nil, prefer: :atom) do
      blocks when is_list(blocks) ->
        normalize_blocks(blocks)

      text when is_binary(text) ->
        [%{type: "text", text: text}]

      _ ->
        fallback =
          Enum.find_value([:text, :output], &Schema.get_field(data, &1, nil, prefer: :atom))

        case fallback do
          text when is_binary(text) -> [%{type: "text", text: text}]
          other when not is_nil(other) -> [%{type: "text", text: JSON.encode!(other)}]
          nil -> []
        end
    end
  end

  defp normalize_blocks(blocks) do
    Enum.flat_map(blocks, fn
      block when is_binary(block) ->
        if block == "", do: [], else: [%{type: "text", text: block}]

      block when is_map(block) ->
        case normalize_block(block) do
          nil -> []
          normalized -> [normalized]
        end

      _ ->
        []
    end)
  end

  defp normalize_block(block) do
    type =
      case Schema.get_field(block, :type, nil, prefer: :atom) do
        t when is_atom(t) and not is_nil(t) -> Atom.to_string(t)
        t when is_binary(t) -> t
        _ -> nil
      end

    case type do
      "text" ->
        text = Schema.get_field(block, :text, "", prefer: :atom)

        %{type: "text", text: text}
        |> maybe_put_field(:metadata, Schema.get_field(block, :metadata, nil, prefer: :atom))
        |> maybe_put_field(
          :provider_meta,
          Schema.get_field(block, :provider_meta, nil, prefer: :atom)
        )

      "thinking" ->
        text =
          Schema.get_field(block, :text, nil, prefer: :atom) ||
            Schema.get_field(block, :thinking, nil, prefer: :atom) ||
            ""

        %{type: "thinking", text: text}
        |> maybe_put_field(:signature, Schema.get_field(block, :signature, nil, prefer: :atom))
        |> maybe_put_field(:encrypted?, Schema.get_field(block, :encrypted?, nil, prefer: :atom))
        |> maybe_put_field(:provider, Schema.get_field(block, :provider, nil, prefer: :atom))
        |> maybe_put_field(:format, Schema.get_field(block, :format, nil, prefer: :atom))
        |> maybe_put_field(:index, Schema.get_field(block, :index, nil, prefer: :atom))
        |> maybe_put_field(
          :provider_meta,
          Schema.get_field(block, :provider_meta, nil, prefer: :atom)
        )
        |> maybe_put_field(:metadata, Schema.get_field(block, :metadata, nil, prefer: :atom))

      "image" ->
        media_type =
          Schema.get_field(block, :media_type, nil, prefer: :atom) ||
            Schema.get_field(block, :mime_type, nil, prefer: :atom)

        %{type: "image"}
        |> maybe_put_field(:data, Schema.get_field(block, :data, nil, prefer: :atom))
        |> maybe_put_field(:encoding, Schema.get_field(block, :encoding, nil, prefer: :atom))
        |> maybe_put_field(:url, Schema.get_field(block, :url, nil, prefer: :atom))
        # The built-in read tool persists `mime_type`; legacy attachments use
        # `media_type`. Preserve both when projecting cross-provider history.
        |> maybe_put_field(:media_type, media_type)
        |> maybe_put_field(:metadata, Schema.get_field(block, :metadata, nil, prefer: :atom))

      "image_url" ->
        %{type: "image_url", url: Schema.get_field(block, :url, nil, prefer: :atom)}
        |> maybe_put_field(:media_type, Schema.get_field(block, :media_type, nil, prefer: :atom))
        |> maybe_put_field(:metadata, Schema.get_field(block, :metadata, nil, prefer: :atom))

      "provider_block" ->
        %{type: "provider_block", data: Schema.get_field(block, :data, nil, prefer: :atom)}
        |> maybe_put_field(:provider, Schema.get_field(block, :provider, nil, prefer: :atom))
        |> maybe_put_field(:metadata, Schema.get_field(block, :metadata, nil, prefer: :atom))

      nil ->
        nil

      other ->
        Map.put(block, :type, other)
    end
  end

  defp normalize_tool_calls(tool_calls) when is_list(tool_calls) do
    tool_calls
    |> Enum.filter(fn
      tc when is_map(tc) ->
        id = Schema.get_field(tc, :id, nil, prefer: :atom)
        name = Schema.get_field(tc, :name, nil, prefer: :atom)
        is_binary(id) and is_binary(name) and name != ""

      _ ->
        false
    end)
    |> Enum.map(fn tc ->
      arguments =
        case Schema.get_field(tc, :arguments, %{}, prefer: :atom) do
          json when is_binary(json) ->
            case JSON.decode(json) do
              {:ok, decoded} when is_map(decoded) -> decoded
              _ -> %{}
            end

          args when is_map(args) ->
            args

          _ ->
            %{}
        end

      %{
        id: Schema.get_field(tc, :id, nil, prefer: :atom),
        name: Schema.get_field(tc, :name, nil, prefer: :atom),
        arguments: arguments
      }
      |> maybe_put_field(:metadata, Schema.get_field(tc, :metadata, nil, prefer: :atom))
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp normalize_tool_calls(_), do: []

  # Fork tool-call pairing

  defp do_inject_tool_results([], acc), do: Enum.reverse(acc)

  defp do_inject_tool_results([%{role: "assistant", tool_calls: tool_calls} = msg | rest], acc)
       when is_list(tool_calls) and tool_calls != [] do
    {tool_window, remaining} = split_until_next_turn(rest)

    expected_ids = MapSet.new(tool_calls, & &1.id)

    {tool_window, pending_ids} =
      Enum.map_reduce(tool_window, expected_ids, fn tool, pending ->
        if MapSet.member?(pending, tool.tool_call_id) do
          {tool, MapSet.delete(pending, tool.tool_call_id)}
        else
          {nil, pending}
        end
      end)

    tool_window = Enum.reject(tool_window, &is_nil/1)

    synthetic =
      tool_calls
      |> Enum.filter(fn tc -> MapSet.member?(pending_ids, tc.id) end)
      |> Enum.map(fn tc ->
        %{
          role: "tool",
          tool_call_id: tc.id,
          name: tc.name,
          is_error: true,
          content: [%{type: "text", text: @interrupted_tool_text}]
        }
      end)

    # Keep real tool results and inject missing synthetic ones right after the assistant turn
    acc =
      [msg | tool_window ++ synthetic]
      |> Enum.reduce(acc, fn item, inner_acc -> [item | inner_acc] end)

    do_inject_tool_results(remaining, acc)
  end

  # A cutoff or an interrupted imported turn can leave an output without a call.
  # Sending it as a tool response would be invalid; it stays in the transcript.
  defp do_inject_tool_results([%{role: "tool"} | rest], acc),
    do: do_inject_tool_results(rest, acc)

  defp do_inject_tool_results([msg | rest], acc) do
    do_inject_tool_results(rest, [msg | acc])
  end

  defp split_until_next_turn(messages) do
    Enum.split_while(messages, fn
      %{role: "tool"} -> true
      _ -> false
    end)
  end

  # Tool selection & normalization

  defp select_tools(agent, tool_specs) do
    selected = Schema.get_field(agent, :tools, nil, prefer: :atom)

    raw_tools =
      cond do
        tool_specs != [] ->
          Enum.filter(
            tool_specs,
            &H.Tool.selected?(Schema.get_field(&1, :name, nil, prefer: :atom), selected)
          )

        is_list(selected) and Enum.all?(selected, &is_map/1) ->
          selected

        true ->
          []
      end

    Enum.map(raw_tools, fn spec ->
      schema =
        Schema.get_field(spec, :parameters_schema, nil, prefer: :atom) ||
          Schema.get_field(spec, :parameter_schema, nil, prefer: :atom) ||
          %{"type" => "object", "properties" => %{}}

      %{
        name: Schema.get_field(spec, :name, nil, prefer: :atom),
        description: Schema.get_field(spec, :description, "", prefer: :atom),
        parameters_schema: schema
      }
    end)
  end

  # Field helpers (atom or string keys without dynamic atom creation)

  defp entry_id(%{id: id}), do: id
  defp entry_id(%{"id" => id}), do: id
  defp entry_id(_), do: nil

  defp entry_kind(%{kind: kind}), do: kind
  defp entry_kind(%{"kind" => kind}), do: kind
  defp entry_kind(_), do: nil

  defp entry_data(%{data: data}) when is_map(data), do: data
  defp entry_data(%{"data" => data}) when is_map(data), do: data
  defp entry_data(_), do: %{}

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_meta(msg, data) do
    case Schema.get_field(data, :metadata, nil, prefer: :atom) do
      %{} = meta when map_size(meta) > 0 -> Map.put(msg, :metadata, meta)
      _ -> msg
    end
  end
end
