defmodule H.Context.ReqLLM do
  @moduledoc false

  alias H.Schema
  alias ReqLLM.Message
  alias ReqLLM.Message.{ContentPart, ReasoningDetails}
  alias ReqLLM.ToolCall

  @tool_wire_id ~r/\A[A-Za-z0-9_-]{1,64}\z/

  @spec to_req_llm(map()) :: {ReqLLM.Context.t(), [ReqLLM.Tool.t()]}
  def to_req_llm(request_map) when is_map(request_map) do
    req_tools =
      request_map
      |> Schema.get_field(:tools, [], prefer: :atom)
      |> Enum.map(&to_req_llm_tool/1)

    google_model = google_model_id(Schema.get_field(request_map, :model, nil, prefer: :atom))

    req_messages =
      request_map
      |> Schema.get_field(:messages, [], prefer: :atom)
      |> normalize_wire_call_ids()
      |> Enum.map(&to_req_llm_message(&1, google_model))

    req_context = %ReqLLM.Context{
      messages: req_messages,
      tools: req_tools
    }

    {req_context, req_tools}
  end

  # Pi saves a combined call|item ID; Responses takes only a bounded call ID
  # (and ReqLLM does not need the old item ID). Hash the full original instead
  # of truncating or splitting, which could collapse distinct calls. Reserve
  # existing valid IDs so an imported alias never takes a native call's ID.
  defp normalize_wire_call_ids(messages) do
    ids =
      messages
      |> Enum.flat_map(fn
        %{role: "assistant"} = msg ->
          msg
          |> Schema.get_field(:tool_calls, [], prefer: :atom)
          |> Enum.map(&Schema.get_field(&1, :id, nil, prefer: :atom))

        %{role: "tool"} = msg ->
          [Schema.get_field(msg, :tool_call_id, nil, prefer: :atom)]

        _ ->
          []
      end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    {valid, invalid} = Enum.split_with(ids, &Regex.match?(@tool_wire_id, &1))

    {aliases, _used} =
      Enum.reduce(invalid, {%{}, MapSet.new(valid)}, fn id, {aliases, used} ->
        alias_id = unused_wire_call_id(id, used, 0)
        {Map.put(aliases, id, alias_id), MapSet.put(used, alias_id)}
      end)

    if map_size(aliases) == 0 do
      messages
    else
      Enum.map(messages, fn
        %{role: "assistant", tool_calls: calls} = msg ->
          %{msg | tool_calls: Enum.map(calls, &replace_call_id(&1, :id, aliases))}

        %{role: "tool"} = msg ->
          replace_call_id(msg, :tool_call_id, aliases)

        msg ->
          msg
      end)
    end
  end

  defp replace_call_id(map, key, aliases) do
    case Map.fetch(aliases, Schema.get_field(map, key, nil, prefer: :atom)) do
      {:ok, id} -> Map.put(map, key, id)
      :error -> map
    end
  end

  defp unused_wire_call_id(id, used, salt) do
    digest = :crypto.hash(:sha256, [Integer.to_string(salt), <<0>>, id])
    alias_id = "call_h_" <> Base.url_encode64(digest, padding: false)

    if MapSet.member?(used, alias_id),
      do: unused_wire_call_id(id, used, salt + 1),
      else: alias_id
  end

  defp to_req_llm_tool(tool) do
    schema =
      Schema.get_field(tool, :parameters_schema, nil, prefer: :atom) ||
        Schema.get_field(tool, :parameter_schema, nil, prefer: :atom) ||
        []

    ReqLLM.Tool.new!(
      name: Schema.get_field(tool, :name, nil, prefer: :atom),
      description: Schema.get_field(tool, :description, "", prefer: :atom),
      parameter_schema: schema,
      callback: fn _ -> {:error, :managed_by_harness} end
    )
  end

  defp to_req_llm_message(%{role: "system"} = msg, _google_model) do
    %Message{
      role: :system,
      content: to_req_llm_parts(Schema.get_field(msg, :content, [], prefer: :atom)),
      metadata: Schema.get_field(msg, :metadata, %{}, prefer: :atom)
    }
  end

  defp to_req_llm_message(%{role: "user"} = msg, _google_model) do
    %Message{
      role: :user,
      content: to_req_llm_parts(Schema.get_field(msg, :content, [], prefer: :atom)),
      metadata: Schema.get_field(msg, :metadata, %{}, prefer: :atom)
    }
  end

  defp to_req_llm_message(%{role: "assistant"} = msg, google_model) do
    blocks = Schema.get_field(msg, :content, [], prefer: :atom)

    tool_calls =
      msg
      |> Schema.get_field(:tool_calls, [], prefer: :atom)
      |> to_req_llm_tool_calls()
      |> restore_google_call_signatures(msg, google_model)

    reasoning_details = build_reasoning_details(msg, blocks)

    %Message{
      role: :assistant,
      content: to_req_llm_parts(blocks),
      tool_calls: if(tool_calls == [], do: nil, else: tool_calls),
      metadata: Schema.get_field(msg, :metadata, %{}, prefer: :atom),
      reasoning_details: reasoning_details
    }
  end

  defp to_req_llm_message(%{role: "tool"} = msg, _google_model) do
    base_meta = Schema.get_field(msg, :metadata, %{}, prefer: :atom)

    metadata =
      if Schema.get_field(msg, :is_error, false, prefer: :atom) == true do
        Map.put(base_meta, :is_error, true)
      else
        base_meta
      end

    %Message{
      role: :tool,
      name: Schema.get_field(msg, :name, nil, prefer: :atom),
      tool_call_id: Schema.get_field(msg, :tool_call_id, nil, prefer: :atom),
      content: to_req_llm_parts(Schema.get_field(msg, :content, [], prefer: :atom)),
      metadata: metadata
    }
  end

  defp to_req_llm_parts(blocks) when is_list(blocks) do
    Enum.flat_map(blocks, fn block ->
      case to_req_llm_part(block) do
        nil -> []
        part -> [part]
      end
    end)
  end

  defp to_req_llm_part(%{type: "text"} = block) do
    meta = merge_part_metadata(block)
    ContentPart.text(Schema.get_field(block, :text, "", prefer: :atom), meta)
  end

  defp to_req_llm_part(%{type: "thinking"} = block) do
    meta =
      block
      |> merge_part_metadata()
      |> maybe_put_field(:signature, Schema.get_field(block, :signature, nil, prefer: :atom))

    ContentPart.thinking(Schema.get_field(block, :text, "", prefer: :atom), meta)
  end

  # JSON-safe transcript attachments become binary only at the provider boundary.
  defp to_req_llm_part(%{type: "image", encoding: "base64", data: encoded} = block)
       when is_binary(encoded) do
    case Base.decode64(encoded) do
      {:ok, bytes} -> to_req_llm_part(%{block | data: bytes, encoding: nil})
      :error -> nil
    end
  end

  defp to_req_llm_part(%{type: "image"} = block) do
    meta = merge_part_metadata(block)
    raw_data = Schema.get_field(block, :data, nil, prefer: :atom)

    # Older hi clients persisted base64 without an encoding marker. Decode only
    # recognizable image bytes so raw binary callers keep their existing meaning.
    data =
      if is_binary(raw_data) and is_nil(Schema.get_field(block, :encoding, nil, prefer: :atom)) do
        decode_legacy_image_bytes(raw_data)
      else
        raw_data
      end

    url = Schema.get_field(block, :url, nil, prefer: :atom)
    media_type = Schema.get_field(block, :media_type, nil, prefer: :atom) || "image/png"

    cond do
      is_binary(data) ->
        ContentPart.image(data, media_type, meta)

      is_binary(url) and url != "" ->
        part = ContentPart.image_url(url, meta)
        if media_type != "", do: %{part | media_type: media_type}, else: part

      true ->
        nil
    end
  end

  defp to_req_llm_part(%{type: "image_url", url: url} = block) when is_binary(url) do
    meta = merge_part_metadata(block)
    part = ContentPart.image_url(url, meta)

    case Schema.get_field(block, :media_type, nil, prefer: :atom) do
      mt when is_binary(mt) and mt != "" -> %{part | media_type: mt}
      _ -> part
    end
  end

  defp to_req_llm_part(%{type: "provider_block", data: data} = block) when is_map(data) do
    provider =
      normalize_provider_atom(Schema.get_field(block, :provider, nil, prefer: :atom)) || :unknown

    ContentPart.provider_block(
      provider,
      data,
      Schema.get_field(block, :metadata, %{}, prefer: :atom)
    )
  end

  defp to_req_llm_part(_other), do: nil

  defp decode_legacy_image_bytes(data) do
    case Base.decode64(data) do
      {:ok, <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>> = bytes} ->
        bytes

      {:ok, <<255, 216, 255, _::binary>> = bytes} ->
        bytes

      {:ok, <<"GIF", version::binary-size(3), _::binary>> = bytes}
      when version in ["87a", "89a"] ->
        bytes

      {:ok, <<"RIFF", _::binary-size(4), "WEBP", _::binary>> = bytes} ->
        bytes

      _ ->
        data
    end
  end

  defp merge_part_metadata(block) do
    meta = Schema.get_field(block, :metadata, %{}, prefer: :atom)

    case Schema.get_field(block, :provider_meta, nil, prefer: :atom) do
      %{} = pmeta when map_size(pmeta) > 0 -> Map.merge(meta, atomize_known_meta(pmeta))
      _ -> meta
    end
  end

  defp atomize_known_meta(pmeta) do
    Enum.reduce(pmeta, %{}, fn
      {k, v}, acc when k in [:thought_signature, "thought_signature"] ->
        Map.put(acc, :thought_signature, v)

      {k, v}, acc when k in [:signature, "signature"] ->
        Map.put(acc, :signature, v)

      {k, v}, acc ->
        Map.put(acc, k, v)
    end)
  end

  # ReqLLM's normal Gemini history encoder uses a dummy thought signature when
  # H reconstructs a tool call. Completed Gemini streams already retain the
  # original signed parts in provider_meta, but the canonical tool call does
  # not retain its signature. Restore only a signature whose original call is
  # identical to the committed call; sanitized write arguments, forks with
  # altered IDs, and history imported from another model must not be signed.
  # The raw parts are never replayed (they can contain redacted arguments).
  defp google_model_id("google:" <> model), do: model
  defp google_model_id("google_vertex:" <> model), do: model
  defp google_model_id("google-vertex:" <> model), do: model
  defp google_model_id(_), do: nil

  defp restore_google_call_signatures(calls, _msg, nil), do: calls

  defp restore_google_call_signatures(calls, msg, model) do
    meta = Schema.get_field(msg, :provider_meta, %{}, prefer: :atom)

    case {
      Schema.get_field(meta, :model, nil, prefer: :atom),
      Schema.get_field(meta, :google_tool_history, nil, prefer: :atom)
    } do
      {^model, parts} when is_list(parts) and length(parts) <= 64 ->
        Enum.map(calls, &restore_google_call_signature(&1, parts))

      _ ->
        calls
    end
  end

  defp restore_google_call_signature(call, parts) do
    matches =
      Enum.filter(parts, fn
        %{
          "functionCall" => %{"id" => id, "name" => name, "args" => args},
          "thoughtSignature" => signature
        }
        when is_binary(id) and is_binary(name) and is_map(args) and
               is_binary(signature) and byte_size(signature) in 1..4096 ->
          id == call.id and name == call.function.name and
            args == decoded_call_arguments(call) and valid_google_signature?(signature)

        _ ->
          false
      end)

    case matches do
      [%{"thoughtSignature" => signature}] ->
        ToolCall.put_metadata(call, %{thought_signature: signature})

      _ ->
        call
    end
  end

  defp decoded_call_arguments(call) do
    case JSON.decode(call.function.arguments) do
      {:ok, args} when is_map(args) -> args
      _ -> nil
    end
  end

  defp valid_google_signature?(signature) do
    Regex.match?(~r/\A[A-Za-z0-9+\/_-]+={0,2}\z/, signature)
  end

  defp to_req_llm_tool_calls(tool_calls) do
    Enum.map(tool_calls, fn tc ->
      args_json =
        case Schema.get_field(tc, :arguments, %{}, prefer: :atom) do
          json when is_binary(json) -> json
          args -> JSON.encode!(args)
        end

      call =
        ToolCall.new(
          Schema.get_field(tc, :id, nil, prefer: :atom),
          Schema.get_field(tc, :name, nil, prefer: :atom),
          args_json
        )

      case Schema.get_field(tc, :metadata, nil, prefer: :atom) do
        %{} = meta when map_size(meta) > 0 -> ToolCall.put_metadata(call, meta)
        _ -> call
      end
    end)
  end

  defp build_reasoning_details(msg, blocks) do
    case Schema.get_field(msg, :reasoning_details, nil, prefer: :atom) do
      details when is_list(details) and details != [] ->
        Enum.map(details, &to_reasoning_detail_struct/1)

      _ ->
        msg_provider =
          msg
          |> Schema.get_field(:provider_meta, %{}, prefer: :atom)
          |> Schema.get_field(:provider, nil, prefer: :atom)
          |> normalize_provider_atom()

        blocks
        |> Enum.filter(&(&1.type == "thinking"))
        |> Enum.with_index()
        |> Enum.flat_map(fn {block, idx} ->
          pmeta = Schema.get_field(block, :provider_meta, %{}, prefer: :atom)

          signature =
            Schema.get_field(block, :signature, nil, prefer: :atom) ||
              Schema.get_field(pmeta, :signature, nil, prefer: :atom)

          if is_binary(signature) or (is_map(pmeta) and map_size(pmeta) > 0) do
            [
              %ReasoningDetails{
                text: Schema.get_field(block, :text, "", prefer: :atom),
                signature: signature,
                encrypted?: Schema.get_field(block, :encrypted?, false, prefer: :atom) == true,
                provider:
                  normalize_provider_atom(Schema.get_field(block, :provider, nil, prefer: :atom)) ||
                    msg_provider,
                format:
                  Schema.get_field(block, :format, nil, prefer: :atom) ||
                    Schema.get_field(pmeta, :format, nil, prefer: :atom),
                index: Schema.get_field(block, :index, idx, prefer: :atom),
                provider_data: if(is_map(pmeta), do: pmeta, else: %{})
              }
            ]
          else
            []
          end
        end)
        |> case do
          [] -> nil
          list -> list
        end
    end
  end

  defp to_reasoning_detail_struct(%ReasoningDetails{} = detail), do: detail

  defp to_reasoning_detail_struct(detail) when is_map(detail) do
    %ReasoningDetails{
      text: Schema.get_field(detail, :text, nil, prefer: :atom),
      signature: Schema.get_field(detail, :signature, nil, prefer: :atom),
      encrypted?: Schema.get_field(detail, :encrypted?, false, prefer: :atom) == true,
      provider: normalize_provider_atom(Schema.get_field(detail, :provider, nil, prefer: :atom)),
      format: Schema.get_field(detail, :format, nil, prefer: :atom),
      index: Schema.get_field(detail, :index, 0, prefer: :atom),
      provider_data: Schema.get_field(detail, :provider_data, %{}, prefer: :atom)
    }
  end

  defp normalize_provider_atom(atom) when is_atom(atom) and not is_nil(atom), do: atom
  defp normalize_provider_atom("anthropic"), do: :anthropic
  defp normalize_provider_atom("google"), do: :google

  defp normalize_provider_atom(name) when name in ["openai_codex", "openai-codex"],
    do: :openai_codex

  defp normalize_provider_atom("google_vertex"), do: :google_vertex
  defp normalize_provider_atom("openai"), do: :openai
  defp normalize_provider_atom("openrouter"), do: :openrouter
  defp normalize_provider_atom("deepseek"), do: :deepseek
  defp normalize_provider_atom("ollama"), do: :ollama
  defp normalize_provider_atom(_), do: nil

  defp maybe_put_field(map, _key, nil), do: map
  defp maybe_put_field(map, key, value), do: Map.put(map, key, value)
end
