defmodule H.CodeMode.Catalogue.Builtins do
  @moduledoc false

  @entries [
             %{
               id: "fs.read",
               module: H.Tools.Read,
               name: "read",
               base: %{},
               aliases: ["read", "readFile", "open file", "view file"],
               tags: ~w(file filesystem text image inspect contents),
               summary: "Read text lines or an image through the granted execution environment.",
               effect: "filesystem_read",
               signature: "fs.read(arguments: ReadArguments)"
             },
             %{
               id: "fs.write",
               module: H.Tools.Write,
               name: "write",
               base: %{},
               aliases: ["write", "writeFile", "save file", "create file"],
               tags: ~w(file filesystem content overwrite save create),
               summary: "Write a file atomically, creating parent directories as needed.",
               effect: "filesystem_write",
               signature: "fs.write(arguments: WriteArguments)"
             },
             %{
               id: "fs.edit",
               module: H.Tools.Edit,
               name: "edit",
               base: %{},
               aliases: ["edit", "replace text", "patch file"],
               tags: ~w(file filesystem replacement patch modify change),
               summary: "Apply exact, unique, non-overlapping text replacements in a file.",
               effect: "filesystem_write",
               signature: "fs.edit(arguments: EditArguments)"
             },
             %{
               id: "exec.bash",
               module: H.Tools.Bash,
               name: "bash",
               base: %{},
               aliases: ["bash", "shell", "run command", "terminal"],
               tags: ~w(exec shell command process script terminal build test),
               summary:
                 "Run a shell command in the granted execution environment; unsafe to replay.",
               effect: "external_process",
               signature: "exec.bash(arguments: BashArguments)"
             },
             %{
               id: "history.search",
               module: H.Tools.SearchHistory,
               name: "search_history",
               base: %{},
               aliases: [
                 "search_history",
                 "searchHistory",
                 "prior messages",
                 "earlier conversation"
               ],
               tags:
                 ~w(history conversation transcript messages previous earlier compaction reset substring),
               summary: "Search visible raw conversation history by case-insensitive substring.",
               effect: "history_read",
               signature: "history.search(arguments: SearchHistoryArguments)"
             },
             %{
               id: "signals.wait",
               module: H.Tools.WaitSignal,
               name: "wait_signal",
               base: %{},
               aliases: ["wait_signal", "wait signal", "external wake"],
               tags: ~w(signal wait topic timeout external event queue),
               summary:
                 "Consume one queued or future signal; the waiter ends with this invocation.",
               effect: "signal_consumption",
               signature: "signals.wait(arguments: SignalArguments)"
             }
           ] ++
             Enum.map(["wait", "start", "await"], fn mode ->
               %{
                 id: "agents." <> mode,
                 module: H.Tools.Subagent,
                 name: "subagent",
                 base: %{"mode" => mode},
                 aliases: ["subagent " <> mode, "child " <> mode],
                 tags: ~w(agent subagent child submission delegation parallel),
                 summary:
                   case mode do
                     "wait" ->
                       "Submit child work and await it; this invocation owns cancellation of that submission."

                     "start" ->
                       "Submit background child work that may outlive this invocation; return exact IDs."

                     "await" ->
                       "Observe an exact child submission without acquiring cancellation ownership."
                   end,
                 effect:
                   if(mode == "await", do: "submission_observation", else: "child_submission"),
                 signature: "agents." <> mode <> "(arguments: AgentArguments)"
               }
             end) ++
             [
               %{
                 id: "workspace.get",
                 module: H.Tools.Workspace,
                 name: "workspace",
                 base: %{"op" => "get"},
                 aliases: ["workspace layout", "get layout", "list panes"],
                 tags: ~w(workspace layout panes split preset arrange ui),
                 summary: "Inspect the session workspace pane layout and available presets.",
                 effect: "workspace_read",
                 signature: "workspace.get(arguments: WorkspaceGetArguments)"
               },
               %{
                 id: "workspace.open_pane",
                 module: H.Tools.Workspace,
                 name: "workspace",
                 base: %{"op" => "open_pane"},
                 aliases: ["open pane", "show pane", "split pane"],
                 tags: ~w(workspace layout pane split tab preview artifact sidebar float),
                 summary:
                   "Open, focus, or update a tiled or floating pane in the session workspace.",
                 effect: "workspace_layout",
                 signature: "workspace.open_pane(arguments: WorkspaceOpenPaneArguments)"
               },
               %{
                 id: "workspace.close_pane",
                 module: H.Tools.Workspace,
                 name: "workspace",
                 base: %{"op" => "close_pane"},
                 aliases: ["close pane", "remove pane"],
                 tags: ~w(workspace layout pane close collapse),
                 summary: "Close an open workspace pane and collapse its parent split.",
                 effect: "workspace_layout",
                 signature: "workspace.close_pane(arguments: WorkspaceClosePaneArguments)"
               },
               %{
                 id: "workspace.arrange",
                 module: H.Tools.Workspace,
                 name: "workspace",
                 base: %{"op" => "arrange"},
                 aliases: [
                   "arrange workspace",
                   "apply preset",
                   "resize split",
                   "move pane",
                   "tab pane",
                   "activate tab",
                   "float pane",
                   "dock pane"
                 ],
                 tags:
                   ~w(workspace layout arrange move swap tab resize float dock focus preset reset),
                 summary:
                   "Arrange panes, combine or switch tabs, resize splits, float/dock windows, focus a pane, or apply a preset.",
                 effect: "workspace_layout",
                 signature: "workspace.arrange(arguments: WorkspaceArrangeArguments)"
               }
             ]

  def entries, do: @entries

  def definition(entry) do
    Map.merge(card(entry), %{
      "signature" => entry.signature,
      "input_schema" => input_schema(entry),
      "aliases" => entry.aliases,
      "tags" => entry.tags,
      "capabilities" => [entry.name],
      "execution" => "async_host_call",
      "warnings" => warnings(entry.id),
      "description" => description(entry)
    })
  end

  # These adapters deliberately offer less than the direct coordinator tools.
  defp input_schema(%{id: "agents." <> mode}) do
    properties = H.Tools.Subagent.parameters_schema()["properties"]

    {fields, required} =
      case mode do
        "await" -> {~w(session_id request_id), ~w(session_id request_id)}
        _ -> {~w(prompt session_id title cwd model thinking read_only), ~w(prompt)}
      end

    properties =
      properties
      |> Map.take(fields)
      |> Map.update("request_id", nil, fn schema ->
        Map.put(
          schema,
          "description",
          "Exact child submission request ID to observe; required, never inferred from the latest request."
        )
      end)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    %{
      "type" => "object",
      "properties" => properties,
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp input_schema(%{id: "signals.wait"}) do
    H.Tools.WaitSignal.parameters_schema()
    |> put_in(["properties", "timeout_ms", "maximum"], 120_000)
    |> put_in(
      ["properties", "timeout_ms", "description"],
      "Optional wait timeout (100..120000 ms), also bounded by the remaining invocation deadline."
    )
  end

  defp input_schema(%{id: "workspace." <> op}) do
    properties = H.Tools.Workspace.parameters_schema()["properties"]

    {fields, required} =
      case op do
        "get" ->
          {[], []}

        "open_pane" ->
          {~w(kind pane_id new_pane title target position relative_to ratio focus path params x y w h),
           ~w(kind)}

        "close_pane" ->
          {~w(pane_id), ~w(pane_id)}

        "arrange" ->
          {~w(action pane_id target_pane_id side split_id ratio index focus preset_id x y w h),
           ~w(action)}
      end

    %{
      "type" => "object",
      "properties" => Map.take(properties, fields),
      "required" => required,
      "additionalProperties" => false
    }
  end

  defp input_schema(entry), do: entry.module.parameters_schema()

  defp description(%{name: name} = entry) when name in ["subagent", "wait_signal"],
    do:
      entry.summary <>
        " Waiting retains the runner and is bounded by the outer invocation deadline; it does not park a durable inner task."

  defp description(entry), do: entry.module.description()

  defp card(entry) do
    %{
      "id" => entry.id,
      "version" => Map.get(entry, :version, 1),
      "summary" => entry.summary,
      "effects" => [entry.effect],
      "mutating" => entry.module.mutating?(),
      "replay_policy" => Atom.to_string(entry.module.replay()),
      "wait_behavior" =>
        if(entry.name in ["subagent", "wait_signal"],
          do: "resident_invocation",
          else: "bounded_call"
        )
    }
  end

  defp warnings("fs." <> _),
    do: ["Delegated environment access; cwd is not filesystem confinement."]

  defp warnings("exec.bash"),
    do: ["Shell effects use delegated environment access, not sandbox confinement."]

  defp warnings("agents." <> _),
    do: [
      "Lineage is not cancellation ownership. wait owns only its new submission; start is background; await only observes. Partial effects are never rolled back."
    ]

  defp warnings("signals.wait"),
    do: [
      "Signals have competing consumers, not broadcast delivery. Durable consumption does not guarantee observation by JavaScript. No waiter is resumed after restart."
    ]

  defp warnings(_), do: []
end
