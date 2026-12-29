defmodule H.CodeMode.Contracts do
  @moduledoc false

  alias H.CodeMode.Contracts.Schema

  @fixed ~w(fs.read fs.write fs.edit exec.bash history.search agents.wait signals.wait)
  @descriptor "type Descriptor = { function: string; arguments: Record<string, unknown>; label?: string };"
  @envelope "type Result = { task_id: string | null; entry_id: string | null; function: string | null; label: string | null; is_error: boolean; diagnostic: string | null; content: Array<{ type: \"text\"; text: string }>; value: Value | null; truncated: boolean };"
  @notes [
    "Builders return descriptors, not results or promises of host I/O. Return h.plan([...], {on_error: \"continue\", reduce: source}) explicitly; even await on a builder performs no tool call.",
    "TypeScript-style declarations are compact approximations, not validators. input_schema is authoritative: bounds, patterns, extra-property rules and oneOf exclusivity still apply. Unsupported, referenced or over-budget shapes become unknown; descriptions/defaults are not code. Type display caps: 4096 bytes, 128 schema nodes, depth 6, 24 properties, 8 union branches and 16 enum literals.",
    "label is optional (at most 160 UTF-8 bytes). Plans are sequential, at most 64 operations and 256 KiB JSON; source/reduce at most 32 KiB. Discovery grants no authority; dispatch checks current capabilities.",
    "on_error stop skips remaining calls and reduction after a failure; continue permits reduction of failures. Inspect is_error, diagnostic and truncated, not only value. Reducers cannot schedule further calls."
  ]
  @result_notes [
    "Only projected public text and allowlisted fields are available, never arbitrary details, private reasoning or image bytes. This is projection, not secret detection in public text.",
    "task_id and entry_id are string pointers to committed evidence, not JavaScript numbers. Malformed identifiers/metadata become null. Optional value fields may be absent; malformed scalar fields become null.",
    "Each result is at most 32768 JSON bytes, with at most 256 content blocks and 100 history matches. Oversized evidence retains identity/error metadata, replaces content with a notice, sets value null and truncated true. Omitted blocks/images also set truncated; inspect the source entry for full evidence."
  ]

  # This is a pure metadata boundary. In particular it must not depend on Catalogue:
  # Catalogue calls enrich after resolving its own authorized definition.
  @doc "Adds bounded contracts/examples and refines the signature; other input metadata is unchanged."
  @spec enrich(map()) :: map()
  def enrich(definition) when is_map(definition) do
    id = definition["id"]
    arguments = Schema.render(definition["input_schema"])
    signature = signature(id)
    {value, semantics} = result_contract(id)

    Map.merge(definition, %{
      "signature" => signature,
      "declaration" => "type Arguments = #{arguments};\n#{@descriptor}\n#{signature};",
      "contract_notes" => @notes,
      "result_contract" => %{
        "declaration" => "type Value = #{value};\n#{@envelope}",
        "semantics" => semantics,
        "notes" => @result_notes
      },
      "examples" => examples(id)
    })
  end

  defp signature(id) when id in @fixed,
    do: "h.#{id}(arguments: Arguments, label?: string): Descriptor"

  defp signature(id),
    do:
      "h.call(function_id: #{Schema.literal_id(id)}, arguments: Arguments, label?: string): Descriptor"

  defp result_contract("fs.read") do
    {"{ content: string; metadata: { path?: string | null; start_line?: number | null; lines_read?: number | null; has_more?: boolean | null; truncated_by_bytes?: boolean | null; mime_type?: string | null; bytes?: number | null } }",
     "value.content is formatted public read text, including line numbers and truncation notices, NOT raw file bytes. Do not JSON.parse it as a raw file. Images become an omission notice plus available metadata and entry_id. has_more/truncated_by_bytes mark incomplete reads."}
  end

  defp result_contract("fs.write") do
    {"{ path?: string | null; bytes?: number | null }",
     "value contains only the reported path and byte count; content contains public status/error text. A receipt is not a later filesystem snapshot."}
  end

  defp result_contract("fs.edit") do
    {"{ path?: string | null; edits_applied?: number | null; index?: number | null }",
     "value contains only reported path, applied count and optional edit index (including error context). Original/replacement text and arbitrary error details are not projected."}
  end

  defp result_contract("exec.bash") do
    {"{ content: string; exit_code?: number | null; truncated?: boolean | null; skipped_bytes?: number | null; full_output_path?: string | null; sanitized?: boolean | null; reason?: string | null }",
     "value.content is public shell output/status text, not guaranteed stdout-only or JSON. full_output_path is a reference, not loaded contents. Check is_error, exit_code and truncation; shell effects are unsafe to replay."}
  end

  defp result_contract("history.search") do
    {"{ query?: string | null; count?: number | null; matches: Array<{ id?: string | null; kind?: string | null; snippet?: string | null }> }",
     "value.matches contains bounded history snippets, not complete entries; match IDs are strings. count/query are present only when reported. Search is case-insensitive substring matching over visible raw history."}
  end

  defp result_contract("agents.wait") do
    {"{ answer: string; status?: string | null; child_session_id?: string | null; session_id?: string | null; request_id?: string | null }",
     "value.answer is the child's public answer/status text, not private reasoning or guaranteed JSON. This spawns a NEW read-only child with mode wait and read_only true; existing session_id/request_id controls are forbidden. A report is not proof of audit completeness."}
  end

  defp result_contract("signals.wait") do
    {"{ topic?: string | null; signal_id?: string | null; request_id?: string | null; timed_out?: boolean | null }",
     "value contains only signal identity/topic and timeout metadata. Arbitrary signal payload details are not structured reducer values; existing public tool text remains in content. The coordinator parks without an evaluator worker."}
  end

  defp result_contract(_) do
    {"null",
     "Use h.call with the exact authorized function ID; no extension namespace helper is implied. Unknown/extension functions have value null. Read only the bounded public text in content plus envelope metadata; no extension details or output schema are exposed."}
  end

  defp examples(id) when id in @fixed do
    {arguments, projection} = example_data(id)

    reducer =
      "return results.map(r => ({entry_id: r.entry_id, is_error: r.is_error, diagnostic: r.diagnostic, truncated: r.truncated, #{projection}}));"

    plan = %{
      "type" => "h.code.plan",
      "version" => 1,
      "operations" => [%{"function" => id, "arguments" => arguments, "label" => "example"}],
      "on_error" => "continue",
      "reduce" => reducer
    }

    [
      %{
        "description" =>
          "Illustrative prepare/reduce example, not executed by discovery. Replace input for your workspace. Returning this plan requests real effects after validation/approval; preparation alone executes nothing.",
        "source" =>
          "return h.plan([h.#{id}(input, \"example\")], {on_error: \"continue\", reduce: #{JSON.encode!(reducer)}});",
        "input" => arguments,
        "plan" => plan
      }
    ]
  end

  defp examples(_), do: []

  defp example_data("fs.read"),
    do:
      {%{"path" => "README.md", "offset" => 1, "limit" => 20},
       "formatted_text: r.value?.content ?? null"}

  defp example_data("fs.write"),
    do: {%{"path" => "example.txt", "content" => "hello\n"}, "bytes: r.value?.bytes ?? null"}

  defp example_data("fs.edit"),
    do:
      {%{
         "path" => "example.txt",
         "edits" => [%{"old_text" => "hello", "new_text" => "hello world"}]
       }, "edits_applied: r.value?.edits_applied ?? null"}

  defp example_data("exec.bash"),
    do:
      {%{"command" => "printf 'hello\\n'", "timeout_ms" => 1000},
       "output: r.value?.content ?? null, exit_code: r.value?.exit_code ?? null"}

  defp example_data("history.search"),
    do: {%{"query" => "design decision", "limit" => 3}, "matches: r.value?.matches ?? null"}

  defp example_data("agents.wait"),
    do:
      {%{
         "prompt" =>
           "Read README.md and summarize its purpose. Cite evidence; report missing evidence. Do not modify files.",
         "mode" => "wait",
         "read_only" => true
       }, "answer: r.value?.answer ?? null"}

  defp example_data("signals.wait"),
    do:
      {%{"topic" => "example:ready", "timeout_ms" => 100},
       "timed_out: r.value?.timed_out ?? null"}
end
