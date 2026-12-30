defmodule H.Session.Compaction do
  @moduledoc """
  Manual `/compact` policy, safe provider-visible prefix projection, boundary
  selection, and single-call summarization for `H` sessions.

  Compaction is append-only: previous entries are never mutated or deleted.
  `prepare/2` selects a real committed `kept_from_id` boundary preserving
  user/tool pairing and excluding `!!`/hidden entries, then reuses `H.Context`
  to project the already provider-visible prefix (including any prior compaction
  summary). `summarize/5` runs one `H.Provider` call and validates the output
  before returning `"compaction"` entry data for `H.Context`.
  """

  alias H.{Context, Schema}

  @default_keep_recent_chars 20_000
  @default_max_summary_tokens 16_384
  @tool_result_max_chars 2_000
  @image_base_tokens 1_024
  @image_bytes_per_token 512

  @summarization_system_prompt """
  You are a context summarization assistant. Read the conversation history and produce a concise structured checkpoint summary so another assistant can continue the work.

  Do NOT continue the conversation, answer open questions in the transcript, or call tools. Output ONLY the summary. Aim for at most 2,000 words; prioritize facts needed to continue.\
  """

  @summarization_prompt """
  Summarize the conversation above into a concise checkpoint using these sections:

  ## Goal
  ## Constraints & Preferences
  ## Progress (Done / In Progress / Blocked)
  ## Key Decisions
  ## Next Steps
  ## Critical Context

  Preserve exact file paths, function names, and error messages.\
  """

  @update_summarization_prompt """
  Incorporate the new conversation messages above into the existing summary in <previous-summary> tags.
  Preserve still-relevant facts, update completed/in-progress work, decisions, and next steps, and keep exact file paths, function names, and error messages.\
  """

  @type auto_boundary_opts :: %{
          required(:cwd) => String.t() | nil,
          required(:limits) => map(),
          required(:keep_recent_chars) => non_neg_integer(),
          required(:provider) => module(),
          optional(:provider_config) => map()
        }

  @type preparation :: %{
          kept_from_id: pos_integer(),
          previous_summary: String.t() | nil,
          projected_messages: [map()],
          kept_entries: [map()],
          max_tokens: pos_integer()
        }

  @type compaction_result :: %{
          optional(:provider_meta) => map(),
          summary: String.t(),
          kept_from_id: pos_integer(),
          instructions: String.t() | nil,
          usage: map()
        }

  @doc "Validates the daemon's scoped token budgets before accepting work."
  @spec validate_limits!(term()) :: map()
  def validate_limits!(limits) when is_map(limits) do
    Enum.each(limits, fn {scope, limit} ->
      valid_scope =
        case scope do
          :default -> true
          {key, value} when key in [:cwd, :model, :provider] -> is_binary(value) and value != ""
          {:cwd, cwd, model} -> is_binary(cwd) and cwd != "" and is_binary(model) and model != ""
          _ -> false
        end

      unless valid_scope and (limit == :off or (is_integer(limit) and limit > 0)),
        do: raise(ArgumentError, "invalid auto_compaction scope or threshold: #{inspect(scope)}")
    end)

    limits
  end

  def validate_limits!(_),
    do: raise(ArgumentError, "auto_compaction must be a map of scoped thresholds")

  @doc "Returns a useful cut, `:no_progress` for an oversized uncuttable request, or nil below budget."
  @spec auto_boundary([map()], map(), auto_boundary_opts()) :: pos_integer() | :no_progress | nil
  def auto_boundary(
        entries,
        %{model: model} = request,
        %{cwd: cwd, limits: limits, keep_recent_chars: keep_chars, provider: adapter} = opts
      )
      when is_list(entries) and is_binary(model) and is_map(limits) and is_integer(keep_chars) and
             is_atom(adapter) do
    config = Map.get(opts, :provider_config, %{})
    [provider | _] = String.split(model, ":", parts: 2)

    limit =
      Enum.find_value(
        [{:cwd, cwd, model}, {:cwd, cwd}, {:model, model}, {:provider, provider}, :default],
        &Map.get(limits, &1)
      ) || model_threshold(adapter, model, config)

    # Estimate a single provider-visible request, not cumulative usage or raw history,
    # without allocating a serialized JSON copy of the transcript on every turn.
    if is_integer(limit) and limit > 0 and
         estimated_json_bytes_exceed?(Map.take(request, [:messages, :tools]), 4 * limit) do
      case prepare(entries, keep_recent_context_bytes: min(keep_chars, 2 * limit)) do
        {:ok, prep} ->
          if useful_auto_cut?(entries, request, prep, limit),
            do: prep.kept_from_id,
            else: :no_progress

        {:error, _no_cut} ->
          :no_progress
      end
    end
  end

  def auto_boundary(_, _, _), do: nil

  @doc "Validates external `compact` command arguments."
  @spec validate_args(term()) :: {:ok, map()} | {:error, String.t()}
  def validate_args(raw_args) do
    Schema.validate_map(raw_args, [
      {:expected_seq, {:int, min: 0}, required: true},
      {:instructions, :string,
       default: nil, nullable: true, blank_as_nil: true, cast: &non_empty_string/1},
      {:when_busy, {:enum, ["reject", "queue"]}, default: "queue"}
    ])
  end

  @doc """
  Prepares a manual compaction plan from ordered transcript `entries` without
  mutating any entry.

  Options:
    * `:keep_recent_chars` - text character budget kept verbatim at the tail (default #{@default_keep_recent_chars})
    * `:keep_recent_context_bytes` - automatic context-size budget, including image allowances and tool arguments
    * `:kept_from_id` - explicit entry ID boundary (must be a visible `"user"` or `"assistant"` entry)
    * `:max_tokens` - output token cap for the summarization call (default #{@default_max_summary_tokens})
  """
  @spec prepare([map()], keyword()) ::
          {:ok, preparation()}
          | {:error, :already_compacted | :nothing_to_compact | :invalid_boundary}
  def prepare(entries, opts \\ []) when is_list(entries) and is_list(opts) do
    case List.last(entries) do
      nil ->
        {:error, :nothing_to_compact}

      last ->
        if entry_kind(last) in ["compaction", "reset"] do
          {:error, :already_compacted}
        else
          do_prepare(entries, opts)
        end
    end
  end

  @doc """
  Serializes projected provider-visible messages into plain text for summarization.
  Omits thinking blocks, provider metadata, and raw image binaries, and
  truncates long tool results at #{@tool_result_max_chars} characters.
  """
  @spec serialize_messages([map()]) :: String.t()
  def serialize_messages(messages) when is_list(messages) do
    messages
    |> Enum.flat_map(&serialize_message/1)
    |> Enum.join("\n\n")
  end

  @doc """
  Builds the single provider-neutral request map for summarizing `preparation`.
  """
  @spec build_request(preparation(), map(), keyword()) :: map()
  def build_request(preparation, agent, opts \\ [])
      when is_map(preparation) and is_map(agent) and is_list(opts) do
    previous_summary = non_empty_string(preparation.previous_summary)
    instructions = normalize_instructions(opts)

    conversation_messages =
      if is_binary(previous_summary) and preparation.projected_messages != [] do
        tl(preparation.projected_messages)
      else
        preparation.projected_messages
      end

    conversation_text = serialize_messages(conversation_messages)

    base_prompt =
      if previous_summary, do: @update_summarization_prompt, else: @summarization_prompt

    prompt =
      if instructions do
        "#{base_prompt}\n\nUser instructions: #{instructions}"
      else
        base_prompt
      end

    prompt_sections =
      if previous_summary do
        [
          "<conversation>\n#{conversation_text}\n</conversation>",
          "<previous-summary>\n#{previous_summary}\n</previous-summary>",
          prompt
        ]
      else
        ["<conversation>\n#{conversation_text}\n</conversation>", prompt]
      end

    prompt_text = Enum.join(prompt_sections, "\n\n")

    %{
      model: Keyword.get(opts, :model) || Schema.get_field(agent, :model, nil, prefer: :atom),
      thinking: summarization_thinking(agent),
      max_tokens: Keyword.get(opts, :max_tokens, preparation.max_tokens),
      messages: [
        %{role: "system", content: [%{type: "text", text: @summarization_system_prompt}]},
        %{role: "user", content: [%{type: "text", text: prompt_text}]}
      ],
      tools: []
    }
  end

  @doc """
  Runs the single `provider_mod.stream_turn/3` summarization call for `preparation`
  and rejects incomplete, truncated, tool-calling, or empty responses.
  """
  @spec summarize(preparation(), map(), module(), map(), keyword()) ::
          {:ok, compaction_result()} | {:error, map()}
  def summarize(preparation, agent, provider_mod, provider_config \\ %{}, opts \\ [])
      when is_map(preparation) and is_map(agent) and is_atom(provider_mod) and
             is_map(provider_config) and is_list(opts) do
    model = Keyword.get(opts, :model) || Schema.get_field(agent, :model, nil, prefer: :atom)

    if not (is_binary(model) and model != "") do
      {:error,
       %{code: "missing_model", message: "No model configured for compaction", retryable: false}}
    else
      emit = Keyword.get(opts, :emit, fn _ev -> :ok end)

      request =
        Keyword.get(opts, :request) ||
          build_request(preparation, agent, Keyword.put(opts, :model, model))

      case provider_mod.stream_turn(provider_config, request, emit) do
        {:ok, resp} ->
          with {:ok, summary, usage} <- validate_response(resp) do
            {:ok,
             %{
               summary: summary,
               kept_from_id: preparation.kept_from_id,
               instructions: normalize_instructions(opts),
               usage: usage
             }
             |> maybe_put_openrouter_model(resp)}
          end

        {:cancelled, _partial} ->
          {:error, %{code: "cancelled", message: "Summarization was cancelled", retryable: false}}

        {:error, reason} when is_map(reason) ->
          {:error, reason}

        {:error, reason} ->
          {:error, %{code: "provider_error", message: inspect(reason), retryable: false}}
      end
    end
  end

  @doc """
  Prepares and executes manual compaction in one call.
  """
  @spec compact([map()], map(), module(), map(), keyword()) ::
          {:ok, compaction_result()}
          | {:error, :already_compacted | :nothing_to_compact | :invalid_boundary | map()}
  def compact(entries, agent, provider_mod, provider_config \\ %{}, opts \\ [])
      when is_list(entries) and is_map(agent) and is_atom(provider_mod) and
             is_map(provider_config) and is_list(opts) do
    with {:ok, preparation} <- prepare(entries, opts) do
      summarize(preparation, agent, provider_mod, provider_config, opts)
    end
  end

  @doc """
  Formats a `compaction_result` into plain JSON-compatible `"compaction"` entry
  `data` consumed by `H.Context`.
  """
  @spec entry_data(compaction_result()) :: map()
  def entry_data(result) when is_map(result) do
    %{
      "summary" => result.summary,
      "kept_from_id" => result.kept_from_id
    }
    |> maybe_put_non_empty_instructions(result[:instructions])
    |> maybe_put_non_empty_json_map("usage", result[:usage])
    |> maybe_put_non_empty_json_map("provider_meta", result[:provider_meta])
  end

  @doc """
  Returns `true` when `entry` is part of the provider-visible conversation
  (never aborted assistant turns, system entries, or `!!`/excluded entries).
  """
  @spec provider_visible_entry?(map()) :: boolean()
  def provider_visible_entry?(entry) when is_map(entry) do
    data = entry_data_map(entry)

    not excluded_entry?(data) and
      case entry_kind(entry) do
        "user" -> true
        "user_shell" -> Schema.get_field(data, :include_in_context, nil, prefer: :atom) == true
        "assistant" -> not Context.aborted_assistant?(entry)
        "tool_result" -> true
        _ -> false
      end
  end

  def provider_visible_entry?(_), do: false

  # A planning allowance, not a provider tokenizer or a price estimate. Encoded
  # image payloads have transport size but are not model-visible base64 text.
  # The same allowance is used for both triggering and selecting the tail.
  defp image_context_bytes(data) when is_binary(data) do
    raw_bytes = div(byte_size(data) * 3, 4)
    4 * (@image_base_tokens + div(raw_bytes + @image_bytes_per_token - 1, @image_bytes_per_token))
  end

  defp image_context_bytes(_), do: 4 * @image_base_tokens

  defp useful_auto_cut?(entries, request, prep, limit) do
    # The summarization prompt aims for 2,000 words; plan for a typical
    # 4,000-character checkpoint, scaled down for deliberately small budgets.
    # The fit check still applies at every limit. For small limits skip only
    # the 10% reduction rule, not the fit rule: a large retained turn or fixed
    # tool overhead cannot be made smaller by cutting history.
    summary_chars = min(4_000, max(64, div(limit, 5)))

    marker = %{
      id: (entry_id(List.last(entries)) || 0) + 1,
      kind: "compaction",
      data: %{
        "summary" => String.duplicate("s", summary_chars),
        "kept_from_id" => prep.kept_from_id
      }
    }

    original = Context.build_request(entries, %{}, []).messages
    projected = Context.build_request(entries ++ [marker], %{}, []).messages
    before = context_bytes(Map.take(request, [:messages, :tools]))
    after_size = before - context_bytes(original) + context_bytes(projected)

    after_size <= 4 * limit and (limit < 5_000 or after_size * 10 <= before * 9)
  end

  defp context_bytes(term),
    do: 1_000_000_000_000 - estimate_json_bytes(term, 1_000_000_000_000, :fast)

  # Auto-compaction context-size estimation

  defp estimated_json_bytes_exceed?(term, max_bytes) do
    rem = estimate_json_bytes(term, max_bytes + 1, :fast)

    cond do
      rem <= 0 ->
        true

      (max_bytes + 1 - rem) * 6 <= max_bytes ->
        false

      true ->
        estimate_json_bytes(term, max_bytes + 1, :exact) <= 0
    end
  end

  defp estimate_json_bytes(_term, remaining, _mode) when remaining <= 0, do: 0
  defp estimate_json_bytes(nil, remaining, _mode), do: remaining - 4
  defp estimate_json_bytes(true, remaining, _mode), do: remaining - 4
  defp estimate_json_bytes(false, remaining, _mode), do: remaining - 5

  defp estimate_json_bytes(atom, remaining, mode) when is_atom(atom),
    do: estimate_json_bytes(Atom.to_string(atom), remaining, mode)

  defp estimate_json_bytes(bin, remaining, :fast) when is_binary(bin),
    do: remaining - (byte_size(bin) + 2)

  defp estimate_json_bytes(bin, remaining, :exact) when is_binary(bin),
    do: json_escaped_binary_bytes(bin, remaining - 2)

  defp estimate_json_bytes(num, remaining, _mode) when is_integer(num),
    do: remaining - integer_decimal_bytes(num)

  defp estimate_json_bytes(num, remaining, _mode) when is_float(num),
    do: remaining - byte_size(Float.to_string(num))

  defp estimate_json_bytes(list, remaining, mode) when is_list(list) do
    case list do
      [] ->
        remaining - 2

      [first | rest] ->
        rem1 = estimate_json_bytes(first, remaining - 2, mode)

        Enum.reduce_while(rest, rem1, fn item, acc ->
          if acc <= 0 do
            {:halt, 0}
          else
            {:cont, estimate_json_bytes(item, acc - 1, mode)}
          end
        end)
    end
  end

  defp estimate_json_bytes(%_{} = struct, remaining, mode) do
    estimate_json_bytes(Map.from_struct(struct), remaining, mode)
  end

  defp estimate_json_bytes(%{type: "image"} = image, remaining, mode),
    do: estimate_image_bytes(image, remaining, mode)

  defp estimate_json_bytes(%{"type" => "image"} = image, remaining, mode),
    do: estimate_image_bytes(image, remaining, mode)

  defp estimate_json_bytes(
         %{type: "image_url", url: "data:image/" <> _} = image,
         remaining,
         mode
       ),
       do: estimate_image_url_bytes(image, remaining, mode)

  defp estimate_json_bytes(
         %{"type" => "image_url", "url" => "data:image/" <> _} = image,
         remaining,
         mode
       ),
       do: estimate_image_url_bytes(image, remaining, mode)

  defp estimate_json_bytes(map, remaining, mode) when is_map(map) do
    if map_size(map) == 0 do
      remaining - 2
    else
      {rem_final, _first?} =
        Enum.reduce_while(map, {remaining - 2, true}, fn {k, v}, {acc, first?} ->
          if acc <= 0 do
            {:halt, {0, false}}
          else
            comma = if first?, do: 0, else: 1
            after_k = estimate_json_key_bytes(k, acc - comma - 1, mode)

            if after_k <= 0 do
              {:halt, {0, false}}
            else
              {:cont, {estimate_json_bytes(v, after_k, mode), false}}
            end
          end
        end)

      rem_final
    end
  end

  defp estimate_json_bytes(_other, remaining, _mode), do: remaining - 4

  defp estimate_image_bytes(image, remaining, mode) do
    data = Schema.get_field(image, :data, nil, prefer: :atom)
    url = Schema.get_field(image, :url, nil, prefer: :atom)

    cond do
      is_binary(data) ->
        without_data = image |> Map.drop([:data, "data", :type, "type"])
        estimate_json_bytes(without_data, remaining - image_context_bytes(data), mode)

      is_binary(url) and String.starts_with?(url, "data:image/") ->
        estimate_image_url_bytes(image, remaining, mode)

      true ->
        without_type = Map.drop(image, [:type, "type"])
        estimate_json_bytes(without_type, remaining - image_context_bytes(nil), mode)
    end
  end

  defp estimate_image_url_bytes(image, remaining, mode) do
    url = Schema.get_field(image, :url, nil, prefer: :atom)

    case String.split(url, ";base64,", parts: 2) do
      [_header, data] ->
        without_url =
          image
          |> Map.delete(:url)
          |> Map.delete("url")
          |> Map.delete(:type)
          |> Map.delete("type")

        estimate_json_bytes(without_url, remaining - image_context_bytes(data), mode)

      _ ->
        estimate_json_bytes(Map.delete(Map.delete(image, :type), "type"), remaining, mode)
    end
  end

  defp estimate_json_key_bytes(k, remaining, mode) when is_binary(k) or is_atom(k),
    do: estimate_json_bytes(k, remaining, mode)

  defp estimate_json_key_bytes(k, remaining, _mode) when is_integer(k),
    do: remaining - (integer_decimal_bytes(k) + 2)

  defp estimate_json_key_bytes(k, remaining, mode),
    do: estimate_json_bytes(to_string(k), remaining, mode)

  defp json_escaped_binary_bytes(<<>>, remaining), do: remaining
  defp json_escaped_binary_bytes(_bin, remaining) when remaining <= 0, do: 0

  defp json_escaped_binary_bytes(<<c, rest::binary>>, remaining)
       when c in [?", ?\\, ?\b, ?\f, ?\n, ?\r, ?\t] do
    json_escaped_binary_bytes(rest, remaining - 2)
  end

  defp json_escaped_binary_bytes(<<c, rest::binary>>, remaining) when c < 0x20 do
    json_escaped_binary_bytes(rest, remaining - 6)
  end

  defp json_escaped_binary_bytes(<<_c, rest::binary>>, remaining) do
    json_escaped_binary_bytes(rest, remaining - 1)
  end

  defp integer_decimal_bytes(0), do: 1
  defp integer_decimal_bytes(n) when n < 0, do: 1 + positive_decimal_bytes(-n)
  defp integer_decimal_bytes(n), do: positive_decimal_bytes(n)

  defp positive_decimal_bytes(n) when n < 10, do: 1
  defp positive_decimal_bytes(n) when n < 100, do: 2
  defp positive_decimal_bytes(n) when n < 1_000, do: 3
  defp positive_decimal_bytes(n) when n < 10_000, do: 4
  defp positive_decimal_bytes(n) when n < 100_000, do: 5
  defp positive_decimal_bytes(n) when n < 1_000_000, do: 6
  defp positive_decimal_bytes(n), do: byte_size(Integer.to_string(n))

  defp model_threshold(H.Provider.ReqLLM, model, config) do
    case H.Provider.ReqLLM.context_window(model, config) do
      window when is_integer(window) and window > 0 ->
        window - min(16_384, div(window, 2))

      _ ->
        96_000
    end
  end

  defp model_threshold(_, _, _), do: 96_000

  defp maybe_put_non_empty_instructions(map, text) when is_binary(text) and text != "",
    do: Map.put(map, "instructions", text)

  defp maybe_put_non_empty_instructions(map, _), do: map

  defp maybe_put_non_empty_json_map(map, key, raw) do
    normalized = Schema.to_json_map(raw || %{})
    if map_size(normalized) > 0, do: Map.put(map, key, normalized), else: map
  end

  defp maybe_put_openrouter_model(result, resp) do
    case get_in(resp, [:provider_meta, :openrouter_returned_model]) do
      model when is_binary(model) ->
        Map.put(result, :provider_meta, %{openrouter_returned_model: model})

      _ ->
        result
    end
  end

  # Preparation & boundary selection

  defp do_prepare(entries, opts) do
    {previous_summary, active_entries} = active_visible_window(entries)

    case select_cut_index(active_entries, opts) do
      {:error, reason} ->
        {:error, reason}

      {:ok, 0} ->
        {:error, :nothing_to_compact}

      {:ok, cut_index} ->
        kept_entries = Enum.drop(active_entries, cut_index)
        kept_from_id = entry_id(hd(kept_entries))

        prefix_entries =
          Enum.filter(entries, fn entry ->
            kind = entry_kind(entry)
            id = entry_id(entry)

            cond do
              kind in ["compaction", "reset"] -> true
              is_integer(id) and id < kept_from_id -> provider_visible_entry?(entry)
              true -> false
            end
          end)

        %{messages: projected_messages} = Context.build_request(prefix_entries, %{}, [])

        {:ok,
         %{
           kept_from_id: kept_from_id,
           previous_summary: previous_summary,
           projected_messages: projected_messages,
           kept_entries: kept_entries,
           max_tokens: positive_opt(opts, :max_tokens, @default_max_summary_tokens)
         }}
    end
  end

  defp active_visible_window(entries) do
    case find_last_head_marker(entries) do
      nil ->
        {nil, Enum.filter(entries, &provider_visible_entry?/1)}

      {marker, marker_idx} ->
        data = entry_data_map(marker)

        {summary, raw_active} =
          case entry_kind(marker) do
            "compaction" ->
              kept_from_id = Schema.get_field(data, :kept_from_id, nil, prefer: :atom)

              active =
                entries
                |> Enum.with_index()
                |> Enum.filter(fn {entry, idx} ->
                  entry_kind(entry) not in ["compaction", "reset"] and
                    (idx > marker_idx or
                       (is_integer(kept_from_id) and entry_id(entry) >= kept_from_id))
                end)
                |> Enum.map(&elem(&1, 0))

              raw_summary =
                Schema.get_field(data, :summary, nil, prefer: :atom) ||
                  Schema.get_field(data, :text, nil, prefer: :atom)

              {extract_summary_text(raw_summary), active}

            "reset" ->
              active =
                entries
                |> Enum.drop(marker_idx + 1)
                |> Enum.reject(&(entry_kind(&1) in ["compaction", "reset"]))

              raw_handoff =
                Enum.find_value(
                  [:handoff, :note, :text, :summary],
                  &Schema.get_field(data, &1, nil, prefer: :atom)
                )

              {extract_summary_text(raw_handoff), active}
          end

        {summary, Enum.filter(raw_active, &provider_visible_entry?/1)}
    end
  end

  defp select_cut_index(active_entries, opts) do
    case Keyword.fetch(opts, :kept_from_id) do
      {:ok, kept_from_id} when is_integer(kept_from_id) and kept_from_id > 0 ->
        case Enum.find_index(active_entries, &(entry_id(&1) == kept_from_id)) do
          nil ->
            {:error, :invalid_boundary}

          idx ->
            if entry_kind(Enum.at(active_entries, idx)) in ["user", "user_shell", "assistant"] do
              {:ok, idx}
            else
              {:error, :invalid_boundary}
            end
        end

      {:ok, _invalid} ->
        {:error, :invalid_boundary}

      :error ->
        cut_points =
          active_entries
          |> Enum.with_index()
          |> Enum.flat_map(fn {entry, idx} ->
            if entry_kind(entry) in ["user", "user_shell", "assistant"] and
                 is_integer(entry_id(entry)),
               do: [idx],
               else: []
          end)

        case cut_points do
          [] ->
            {:error, :nothing_to_compact}

          [first_cut | _] ->
            case Keyword.fetch(opts, :keep_recent_context_bytes) do
              {:ok, budget} when is_integer(budget) and budget >= 0 ->
                {:ok,
                 walk_backwards(
                   active_entries,
                   cut_points,
                   first_cut,
                   budget,
                   &entry_context_bytes/1
                 )}

              _ ->
                budget = non_neg_opt(opts, :keep_recent_chars, @default_keep_recent_chars)

                {:ok,
                 walk_backwards(active_entries, cut_points, first_cut, budget, &entry_chars/1)}
            end
        end
    end
  end

  defp walk_backwards(active_entries, cut_points, default_cut, budget, size_fn) do
    active_entries
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.reduce_while(0, fn {entry, idx}, acc ->
      next = acc + size_fn.(entry)

      if next >= budget do
        chosen = Enum.find(cut_points, &(&1 >= idx)) || List.last(cut_points)
        {:halt, {:found, chosen}}
      else
        {:cont, next}
      end
    end)
    |> case do
      {:found, idx} -> idx
      _total -> default_cut
    end
  end

  # Response validation

  defp validate_response(resp) when is_map(resp) do
    finish_reason =
      to_string(
        Schema.get_field(resp, :finish_reason, nil, prefer: :atom) ||
          Schema.get_field(resp, :stop_reason, nil, prefer: :atom) ||
          "stop"
      )

    tool_calls = resp |> Schema.get_field(:tool_calls, [], prefer: :atom) |> List.wrap()
    content = resp |> Schema.get_field(:content, [], prefer: :atom) |> List.wrap()

    has_tool_block? =
      Enum.any?(content, fn
        block when is_map(block) ->
          Schema.get_field(block, :type, nil, prefer: :atom) in [
            "tool_call",
            :tool_call,
            "toolCall",
            :toolCall
          ]

        _ ->
          false
      end)

    cond do
      finish_reason == "error" ->
        {:error,
         %{code: "summarization_error", message: "Summarization failed", retryable: false}}

      finish_reason in ["length", "max_tokens"] ->
        {:error,
         %{
           code: "truncated_summary",
           message: "Summarization hit the token cap and is incomplete",
           retryable: false
         }}

      tool_calls != [] or has_tool_block? ->
        {:error,
         %{
           code: "tool_call_rejected",
           message: "Summarization attempted to call a tool",
           retryable: false
         }}

      true ->
        text = extract_visible_text(content)

        if String.trim(text) == "" do
          {:error,
           %{
             code: "empty_summary",
             message: "Summarization returned an empty summary",
             retryable: false
           }}
        else
          {:ok, text, Schema.get_field(resp, :usage, %{}, prefer: :atom) || %{}}
        end
    end
  end

  # Serialization of H.Context projected messages

  defp serialize_message(%{role: "user", content: blocks}) do
    text = extract_visible_text(blocks)
    visual = visual_omission(blocks)
    if text == "" and visual == "", do: [], else: ["[User]: #{text}#{visual}"]
  end

  defp serialize_message(%{role: "assistant"} = msg) do
    text = extract_visible_text(Map.get(msg, :content, []))

    tool_calls =
      msg
      |> Map.get(:tool_calls, [])
      |> List.wrap()
      |> Enum.map(&format_tool_call/1)

    []
    |> maybe_prepend_line(visual_omission(Map.get(msg, :content, [])) != "", fn ->
      "[Assistant]: #{visual_omission(Map.get(msg, :content, []))}"
    end)
    |> maybe_prepend_line(tool_calls != [], fn ->
      "[Assistant tool calls]: #{Enum.join(tool_calls, "; ")}"
    end)
    |> maybe_prepend_line(text != "", fn -> "[Assistant]: #{text}" end)
  end

  defp serialize_message(%{role: "tool", content: blocks}) do
    text = extract_visible_text(blocks)
    visual = visual_omission(blocks)

    if text == "" and visual == "",
      do: [],
      else: ["[Tool result]: #{truncate_tool_result(text)}#{visual}"]
  end

  defp serialize_message(_), do: []

  defp visual_omission(blocks) do
    count =
      Enum.count(blocks, fn block ->
        is_map(block) and
          Schema.get_field(block, :type, nil, prefer: :atom) in ["image", "image_url"]
      end)

    if count > 0, do: " [#{count} image(s) omitted; visual contents not summarized]", else: ""
  end

  defp maybe_prepend_line(acc, true, build_fn), do: [build_fn.() | acc]
  defp maybe_prepend_line(acc, false, _build_fn), do: acc

  defp format_tool_call(tc) when is_map(tc) do
    name = tc |> Schema.get_field(:name, "", prefer: :atom) |> to_string()
    args = Schema.get_field(tc, :arguments, %{}, prefer: :atom)

    args_str =
      if is_map(args) do
        args
        |> Enum.map(fn {k, v} -> {to_string(k), v} end)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{JSON.encode!(v)}" end)
      else
        ""
      end

    "#{name}(#{args_str})"
  end

  defp truncate_tool_result(text) do
    len = String.length(text)

    if len <= @tool_result_max_chars do
      text
    else
      "#{String.slice(text, 0, @tool_result_max_chars)}\n\n[... #{len - @tool_result_max_chars} more characters truncated]"
    end
  end

  # Helpers

  defp find_last_head_marker(entries) do
    entries
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find(fn {entry, _idx} -> entry_kind(entry) in ["compaction", "reset"] end)
  end

  defp excluded_entry?(data) when is_map(data) do
    Schema.get_field(data, :exclude_from_context, nil, prefer: :atom) == true or
      Schema.get_field(data, :excluded_from_context, nil, prefer: :atom) == true or
      Schema.get_field(data, :include_in_context, nil, prefer: :atom) == false or
      Schema.get_field(data, :mode, nil, prefer: :atom) == "!!" or
      Schema.get_field(data, :prefix, nil, prefer: :atom) == "!!"
  end

  defp entry_chars(entry) do
    data = entry_data_map(entry)

    content_chars =
      if entry_kind(entry) == "user_shell" do
        cmd = Schema.get_field(data, :command, nil, prefer: :atom) || ""
        out = Schema.get_field(data, :output, nil, prefer: :atom) || ""
        byte_size_or_len(cmd) + byte_size_or_len(out)
      else
        case Schema.get_field(data, :content, nil, prefer: :atom) do
          blocks when is_list(blocks) ->
            Enum.reduce(blocks, 0, fn
              t, acc when is_binary(t) -> acc + String.length(t)
              %{type: "text", text: t}, acc when is_binary(t) -> acc + String.length(t)
              %{"type" => "text", "text" => t}, acc when is_binary(t) -> acc + String.length(t)
              _, acc -> acc
            end)

          t when is_binary(t) ->
            String.length(t)

          _ ->
            fallback =
              Schema.get_field(data, :text, nil, prefer: :atom) ||
                Schema.get_field(data, :output, nil, prefer: :atom)

            if is_binary(fallback), do: String.length(fallback), else: 0
        end
      end

    max(1, content_chars)
  end

  defp byte_size_or_len(val) when is_binary(val), do: String.length(val)
  defp byte_size_or_len(_), do: 0

  defp entry_context_bytes(entry) do
    # Include tool-call arguments and image payload allowances, not just text
    # blocks. Entry bookkeeping is small compared with the context payload.
    max(1, context_bytes(entry_data_map(entry)))
  end

  defp extract_visible_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.flat_map(fn
      t when is_binary(t) ->
        if t == "", do: [], else: [t]

      block when is_map(block) ->
        if Schema.get_field(block, :type, nil, prefer: :atom) in ["text", :text] do
          case Schema.get_field(block, :text, nil, prefer: :atom) do
            t when is_binary(t) and t != "" -> [t]
            _ -> []
          end
        else
          []
        end

      _ ->
        []
    end)
    |> Enum.join("")
  end

  defp extract_visible_text(_), do: ""

  defp summarization_thinking(agent) do
    case Schema.get_field(agent, :thinking, nil, prefer: :atom) do
      val when val in [nil, "", "off", :off, "none", :none] -> nil
      _ -> "low"
    end
  end

  defp extract_summary_text(val) when is_binary(val), do: non_empty_string(val)

  defp extract_summary_text(val) when is_list(val),
    do: val |> extract_visible_text() |> non_empty_string()

  defp extract_summary_text(_), do: nil

  defp normalize_instructions(opts) do
    opts
    |> Keyword.get(:instructions, Keyword.get(opts, :custom_instructions))
    |> non_empty_string()
  end

  defp non_empty_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_string(_), do: nil

  defp positive_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> default
    end
  end

  defp non_neg_opt(opts, key, default) do
    case Keyword.get(opts, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> default
    end
  end

  defp entry_id(%{id: id}), do: id
  defp entry_id(%{"id" => id}), do: id
  defp entry_id(_), do: nil

  defp entry_kind(%{kind: kind}), do: kind
  defp entry_kind(%{"kind" => kind}), do: kind
  defp entry_kind(_), do: nil

  defp entry_data_map(%{data: data}) when is_map(data), do: data
  defp entry_data_map(%{"data" => data}) when is_map(data), do: data
  defp entry_data_map(_), do: %{}
end
