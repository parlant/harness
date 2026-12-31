defmodule H.CodeMode.Contracts do
  @moduledoc false

  alias H.CodeMode.Contracts.Schema

  @fixed ~w(fs.read fs.write fs.edit exec.bash history.search signals.wait agents.wait agents.start agents.await workspace.get workspace.open_pane workspace.close_pane workspace.arrange)
  @envelope "type Result = { function: string | null; content: Array<{ type: \"text\"; text: string }>; value: Value | null; truncated: boolean; is_error: boolean; diagnostic: string | null };"
  @notes [
    "Calls perform live host I/O and return Promise<Result>; await the promise to inspect its result. Use tools.call(id, arguments) for an exact function ID, or the documented built-in tools namespace helper. Use ordinary JavaScript control flow to inspect results before making further calls.",
    "TypeScript-style declarations are compact approximations, not validators. input_schema is authoritative: bounds, patterns, extra-property rules and oneOf exclusivity still apply. Unsupported, referenced or over-budget shapes become unknown; descriptions/defaults are not code. Type display caps: 4096 bytes, 128 schema nodes, depth 6, 24 properties, 8 union branches and 16 enum literals.",
    "Tool failures reject with an error carrying {code, message}; use try/catch. Successful calls retain the tool's is_error semantics, including bash exit handling. Inspect is_error, diagnostic and truncated, not only value.",
    "api(query) is async discovery using the same argument schema as discover (including op); it returns the discovery response, not a tool-result envelope. Discovery grants no authority; dispatch checks current capabilities. Interrupted JavaScript is never automatically restarted."
  ]
  @result_notes [
    "Only projected public text and allowlisted fields are available, never arbitrary details, private reasoning or image bytes. This is projection, not secret detection in public text.",
    "The live envelope has function, content, value, truncated, is_error and diagnostic. Optional value fields may be absent; malformed scalar fields become null.",
    "Each result is at most 32768 JSON bytes, with at most 256 content blocks and 100 history matches. Oversized evidence retains function/error metadata, replaces content with a notice, sets value null and truncated true. Omitted blocks/images also set truncated; incomplete evidence is not a full source snapshot."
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
      "declaration" => "type Arguments = #{arguments};\n#{signature};",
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
    do: "tools.#{id}(arguments: Arguments): Promise<Result>"

  defp signature(id),
    do: "tools.call(function_id: #{Schema.literal_id(id)}, arguments: Arguments): Promise<Result>"

  defp result_contract("fs.read") do
    {"{ content: string; metadata: { path?: string | null; start_line?: number | null; lines_read?: number | null; has_more?: boolean | null; truncated_by_bytes?: boolean | null; mime_type?: string | null; bytes?: number | null } }",
     "value.content is formatted public read text, including line numbers and truncation notices, NOT raw file bytes. Do not JSON.parse it as a raw file. Images become an omission notice plus available metadata. has_more/truncated_by_bytes mark incomplete reads."}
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

  defp result_contract("signals.wait") do
    {"{ topic?: string | null; signal_id?: string | null; request_id?: string | null; timed_out?: boolean | null }",
     "Consumes one signal, not a broadcast. Public signal text is in content; arbitrary payload details are not projected. Timeout rejects with signal_timeout. A crash after consumption does not requeue it. Waiting retains the runner and cannot exceed its remaining deadline."}
  end

  defp result_contract("agents." <> mode) when mode in ["wait", "start", "await"] do
    {"{ status?: string | null; child_session_id?: string | null; session_id?: string | null; conversation_id?: string | null; request_id?: string | null; answer: string }",
     "IDs identify ordinary durable child work, not inner tool tasks. wait owns cancellation of its new submission; start hands off background work; await requires an exact request ID and only observes. answer is bounded public status/result text. No automatic replay or rollback. The invocation deadline also bounds waiting."}
  end

  defp result_contract("workspace." <> op)
       when op in ["get", "open_pane", "close_pane", "arrange"] do
    {"{ active_pane_id?: string | null; preset_id?: string | null; pane_ids: Array<string>; panes: Array<{ id?: string | null; kind?: string | null; title?: string | null; floating?: boolean | null }>; open_count?: number | null; floating_count?: number | null }",
     "value summarizes the current session workspace layout (active pane, preset ID, open pane summaries, and counts). Full layout details remain in session state; workspace operations affect only session UI arrangement and never modify workspace files."}
  end

  defp result_contract(_) do
    {"null",
     "Use tools.call with the exact authorized function ID; no extension namespace helper is implied. Extension functions have value null. Read only the bounded public text in content plus envelope metadata; no extension details or output schema are exposed."}
  end

  defp examples(id) when id in @fixed do
    {arguments, projection} = example_data(id)

    [
      %{
        "description" =>
          "Illustrative live call, not executed by discovery. Replace input for your workspace. Await performs the host action; catch handles rejected tool calls.",
        "source" =>
          "try { const r = await tools.#{id}(input); return {is_error: r.is_error, diagnostic: r.diagnostic, truncated: r.truncated, #{projection}}; } catch (error) { return {code: error.code, message: error.message}; }",
        "input" => arguments
      }
    ]
  end

  defp examples(_), do: []

  defp example_data("signals.wait"),
    do:
      {%{"topic" => "review.ready", "timeout_ms" => 10_000},
       "timed_out: r.value?.timed_out ?? null, content: r.content"}

  defp example_data("agents.await"),
    do:
      {%{"session_id" => "child-session", "request_id" => "child-request"}, "submission: r.value"}

  defp example_data("agents." <> mode) when mode in ["wait", "start"],
    do:
      {%{
         "prompt" => "Review the README for inconsistencies; do not edit files.",
         "read_only" => true
       }, "submission: r.value"}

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

  defp example_data("workspace.get"),
    do: {%{}, "workspace: r.value"}

  defp example_data("workspace.open_pane"),
    do:
      {%{"kind" => "file_preview", "path" => "README.md", "position" => "right"},
       "workspace: r.value"}

  defp example_data("workspace.close_pane"),
    do: {%{"pane_id" => "preview"}, "workspace: r.value"}

  defp example_data("workspace.arrange"),
    do: {%{"action" => "apply_preset", "preset_id" => "review-workbench"}, "workspace: r.value"}
end
