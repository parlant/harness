defmodule HWeb.SessionLive.Events do
  @moduledoc """
  Shared session, composer, tool-approval, path-completion, and Agent-settings
  LiveView event transitions used by `HWeb.SessionLive`,
  `HWeb.EmbeddedSessionLive`, and `HWeb.PaneLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_event: 3]

  alias HWeb.{
    AgentSettings,
    Backend,
    BranchTriage,
    CatalogActions,
    CatalogState,
    PageTitle,
    PathCompletion,
    SessionRename,
    SlashCommands
  }

  alias HWeb.SessionLive.{
    AgentModal,
    Commands,
    Composer,
    FolderNav,
    State
  }

  @doc "Executes a conversation command envelope via `HWeb.Backend.execute_command/2`."
  @spec execute_conversation_command(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          map(),
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def execute_conversation_command(%{assigns: %{session_id: nil}} = socket, _cmd, _args, _req),
    do: {:noreply, socket}

  def execute_conversation_command(socket, command, args, request_id) do
    envelope = Commands.build_envelope(socket, command, args, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} -> {:noreply, assign(socket, :error_banner, nil)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  @doc "Handles a shared session/conversation UI event, returning `{:noreply, socket}`."
  @spec handle_event(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_event("dismiss_error", _params, socket),
    do: {:noreply, assign(socket, :error_banner, nil)}

  def handle_event("dismiss_info", _params, socket),
    do: {:noreply, assign(socket, :info_banner, nil)}

  def handle_event("toggle_running_context", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_running_context_override, not socket.assigns.show_running_context_pane?)
     |> State.sync_derived_assigns()}
  end

  def handle_event("toggle_folder_subsessions", _params, socket) do
    %FolderNav{} = folder_nav = socket.assigns.folder_nav
    next_nav = %FolderNav{folder_nav | show_subsessions?: not folder_nav.show_subsessions?}

    {:noreply,
     socket
     |> assign(:folder_nav, next_nav)
     |> State.recompute_catalog_assigns()}
  end

  def handle_event("new_session", _params, socket),
    do: Commands.new_session(socket, :keep_draft)

  def handle_event("add_session_tags", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("add_session_tags", %{"tags" => raw_tags}, socket) when is_binary(raw_tags) do
    new_tags =
      raw_tags
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    tags = Enum.uniq(socket.assigns.session_tags ++ new_tags)

    socket =
      case State.save_session_tags(socket, tags) do
        {:ok, socket} -> push_event(socket, "session_tags_added", %{value: raw_tags})
        {:error, socket} -> socket
      end

    {:noreply, socket}
  end

  def handle_event("remove_session_tag", _params, %{assigns: %{session_id: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("remove_session_tag", %{"tag" => tag}, socket) when is_binary(tag) do
    {_result, socket} =
      State.save_session_tags(socket, List.delete(socket.assigns.session_tags, tag))

    {:noreply, socket}
  end

  def handle_event(event, _params, socket)
      when event in ["add_session_tags", "remove_session_tag"],
      do: {:noreply, socket}

  def handle_event("rename_session", %{"sid" => sid, "title" => title}, socket) do
    case socket.assigns.catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        case SessionRename.rename(sid, cid, title) do
          {:ok, %{session: session}} ->
            normalized = CatalogState.normalize_session(session)

            socket =
              if sid == socket.assigns.session_id do
                assign(socket,
                  session: normalized,
                  page_title: PageTitle.session(normalized, sid),
                  error_banner: nil
                )
              else
                assign(socket, :error_banner, nil)
              end

            {:noreply, State.apply_session_to_catalog(socket, normalized)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("rename_session", _params, socket), do: {:noreply, socket}

  def handle_event("triage_branch", %{"cid" => cid} = params, socket) do
    target_sid = State.non_empty(params["sid"]) || socket.assigns.session_id

    if is_nil(target_sid) do
      {:noreply, socket}
    else
      case Backend.triage_branch(target_sid, cid, BranchTriage.params(params)) do
        {:ok, %{session: updated}} ->
          {:noreply, apply_catalog_session_update(socket, updated)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    end
  end

  def handle_event(event, params, socket)
      when event in ["toggle_attention", "stop_session", "archive_session", "unarchive_session"] do
    outcome =
      case event do
        "toggle_attention" -> CatalogActions.toggle_attention(socket.assigns.catalog, params)
        "stop_session" -> CatalogActions.stop_session(socket.assigns.catalog, params)
        "archive_session" -> CatalogActions.archive_session(socket.assigns.catalog, params)
        "unarchive_session" -> CatalogActions.unarchive_session(socket.assigns.catalog, params)
      end

    case outcome do
      {:ok, next_catalog} ->
        sid = params["sid"]
        updated = if is_binary(sid), do: next_catalog.by_id[sid]

        socket =
          if updated,
            do: apply_catalog_session_update(socket, updated),
            else: socket |> assign(:catalog, next_catalog) |> State.recompute_catalog_assigns()

        {:noreply, socket}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}

      :noop ->
        {:noreply, socket}
    end
  end

  def handle_event("composer_change", %{"content" => content} = params, socket)
      when is_binary(content) do
    socket = assign(socket, :composer_text, content)

    socket =
      if params["_target"] == ["attachment"],
        do: assign(socket, :attachment_error, nil),
        else: socket

    {:noreply, socket}
  end

  def handle_event("remove_attachment", %{"ref" => ref}, socket) do
    {:noreply, socket |> Composer.remove_attachment(ref) |> assign(:attachment_error, nil)}
  end

  def handle_event("cancel_fork_edit", _params, socket),
    do: {:noreply, Composer.cancel_fork_edit(socket)}

  def handle_event("select_empty_harness", %{"harness_id" => id}, socket) do
    if Composer.empty_root_session?(socket) and
         Enum.any?(socket.assigns.harnesses, &(&1.id == id)) do
      case Backend.change_session_harness(socket.assigns.session_id, id) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:error_banner, nil)
           |> State.refresh_detail()
           |> State.sync_derived_assigns()}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    else
      {:noreply,
       assign(
         socket,
         :error_banner,
         "Harness can only be changed before the first message in a new session."
       )}
    end
  end

  def handle_event("submit", params, socket) do
    raw_text = if is_binary(params["content"]), do: params["content"], else: ""
    text = State.non_empty(raw_text) || ""
    submit_mode = if params["mode"] == "steer", do: :steer, else: :follow_up

    cond do
      params["destination"] != socket.assigns.composer_destination ->
        {:noreply, socket}

      fork_edit = socket.assigns.fork_edit ->
        if String.trim(raw_text) == "/fork cancel" do
          {:noreply, Composer.cancel_fork_edit(socket)}
        else
          Composer.submit_fork_edit(socket, fork_edit, text, params["request_id"])
        end

      true ->
        dispatch_composer_submit(socket, raw_text, text, submit_mode, params["request_id"])
    end
  end

  def handle_event("continue_run", params, socket) do
    {tag, next_socket} =
      Composer.send_submit(socket, %{"type" => "continue"}, params["request_id"],
        clear_composer?: false
      )

    {tag, State.sync_derived_assigns(next_socket)}
  end

  def handle_event("abort", params, socket) do
    execute_conversation_command(socket, "abort", %{}, params["request_id"])
  end

  def handle_event("abort_task", params, socket) do
    task_id_raw = params["task-id"] || params["task_id"]

    Commands.abort_specific_task(socket, task_id_raw, params["request_id"],
      clear_composer?: false
    )
  end

  def handle_event("approve_tool", params, socket) do
    task_id_raw = params["task-id"] || params["task_id"]
    decision = params["decision"]
    reason = State.non_empty(params["reason"])

    case {Commands.parse_pos_int(task_id_raw), decision} do
      {{:ok, task_id}, d} when d in ["allow", "deny"] ->
        args = State.maybe_put(%{"task_id" => task_id, "decision" => d}, "reason", reason)
        execute_conversation_command(socket, "approve_tool", args, params["request_id"])

      _ ->
        {:noreply, assign(socket, :error_banner, "Invalid tool approval parameters.")}
    end
  end

  def handle_event("configure_approval_policy", params, socket) do
    raw = params["approval_policy"] || params["policy"] || ""

    case AgentSettings.parse_approval_policy(raw) do
      {:ok, policy} ->
        execute_conversation_command(
          socket,
          "configure",
          %{"approval_policy" => policy},
          params["request_id"]
        )

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def handle_event("configure_budget", params, socket) do
    case AgentSettings.parse_or_clear_budget_params(params) do
      {:ok, budget} ->
        execute_conversation_command(
          socket,
          "configure",
          %{"budget" => budget},
          params["request_id"]
        )

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def handle_event("workspace_wait", params, socket) do
    args = Map.take(params, ["action", "task_id", "lease_id"])
    execute_conversation_command(socket, "workspace_wait", args, params["request_id"])
  end

  def handle_event("toggle_codex_credits", %{"allow_credits" => raw}, socket)
      when raw in ["true", "false"] do
    if CatalogState.archived?(socket.assigns.session) do
      {:noreply, socket}
    else
      %AgentModal{} = modal = socket.assigns.agent_modal

      case AgentSettings.toggle_codex_credits(modal.codex_credits, raw == "true") do
        {:ok, next} ->
          {:noreply,
           socket
           |> assign(:agent_modal, %AgentModal{modal | codex_credits: next})
           |> State.assign_model_groups(Backend.list_models())
           |> State.sync_derived_assigns()}

        {:error, next} ->
          {:noreply, assign(socket, :agent_modal, %AgentModal{modal | codex_credits: next})}
      end
    end
  end

  def handle_event("select_agent_settings_tab", %{"tab" => tab}, socket)
      when tab in ["agent", "policy", "budget", "agents"] do
    %AgentModal{} = modal = socket.assigns.agent_modal

    if tab != "agents" or not is_nil(modal.agents_file) do
      {:noreply, assign(socket, :agent_modal, %AgentModal{modal | tab: tab})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    %AgentModal{} = modal = socket.assigns.agent_modal

    case modal.agents_file do
      nil ->
        {:noreply, socket}

      file ->
        {:noreply,
         assign(socket, :agent_modal, %AgentModal{modal | agents_file: %{file | text: text}})}
    end
  end

  def handle_event("save_agent_instructions", %{"text" => text}, socket) when is_binary(text) do
    %AgentModal{} = modal = socket.assigns.agent_modal

    case {modal.agents_file, socket.assigns.session} do
      {agents_file, %{status: status} = session}
      when not is_nil(agents_file) and status != "archived" ->
        {_, file} =
          AgentSettings.save_agents(agents_file, session.env_id || "host", session.cwd, text)

        {:noreply, assign(socket, :agent_modal, %AgentModal{modal | agents_file: file})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("select_provider", %{"provider" => provider}, socket)
      when is_binary(provider) do
    if is_map_key(socket.assigns.model_groups, provider) do
      %AgentModal{} = current_modal = socket.assigns.agent_modal
      modal = %AgentModal{current_modal | provider_filter: provider}
      {:noreply, socket |> assign(:agent_modal, modal) |> State.sync_derived_assigns()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("configure", params, socket) do
    args = build_configure_args(params, socket.assigns)

    if map_size(args) == 0 do
      {:noreply, socket}
    else
      execute_conversation_command(socket, "configure", args, params["request_id"])
    end
  end

  def handle_event("complete_path", params, socket) do
    kind = params["kind"] || "path"
    prefix = if is_binary(params["prefix"]), do: params["prefix"], else: ""
    session = socket.assigns.session
    picker = socket.assigns.picker
    env_id = if(session, do: session.env_id) || picker.env_id || "host"
    fallback_cwd = completion_fallback_cwd(kind, session, picker.path)

    result =
      case kind do
        k when k in ["directory", "picker_directory"] ->
          PathCompletion.complete_directories(env_id, fallback_cwd, prefix)

        "workspace_file" ->
          if is_binary(socket.assigns.session_id),
            do: PathCompletion.complete_session_files(socket.assigns.session_id, prefix),
            else: {:ok, []}

        _ ->
          PathCompletion.complete_paths(env_id, fallback_cwd, prefix,
            shell?: params["shell"] == true
          )
      end

    items =
      case result do
        {:ok, list} -> list
        _ -> []
      end

    default_target = Map.get(socket.assigns, :dom_prefix, "") <> "prompt-input"

    {:noreply,
     push_event(socket, "completion_results", %{
       lookup_id: params["lookup_id"],
       target_id: params["target_id"] || default_target,
       kind: kind,
       prefix: prefix,
       items: items
     })}
  end

  def handle_event("edit_entry", %{"entry_id" => entry_id}, socket) when is_binary(entry_id) do
    {:noreply, Composer.begin_fork_edit(socket, entry_id, socket.assigns.conversation_id)}
  end

  def handle_event("load_earlier", _params, socket),
    do: {:noreply, State.load_earlier(socket)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # Private helpers

  defp build_configure_args(params, assigns) do
    groups = assigns.model_groups
    current = assigns.agent["model"]

    provider =
      assigns.agent_modal.provider_filter || AgentSettings.model_provider(groups, current)

    models = groups[provider] || []
    thinking_levels = assigns.thinking_levels

    candidate =
      case params["_target"] do
        ["model"] -> Map.take(params, ["model"])
        ["thinking"] -> Map.take(params, ["thinking"])
        nil -> Map.take(params, ["model", "thinking"])
        _ -> %{}
      end

    Map.reject(candidate, fn
      {"model", id} ->
        id == current or not Enum.any?(models, &(&1.id == id))

      {"thinking", level} ->
        level == assigns.agent["thinking"] or level not in thinking_levels
    end)
  end

  defp dispatch_composer_submit(socket, raw_text, text, submit_mode, request_id) do
    case SlashCommands.parse_input(raw_text) do
      {:command, cmd, arg} when submit_mode != :steer ->
        {tag, next_socket} = Commands.execute_slash_command(socket, cmd, arg, request_id)
        {tag, State.sync_derived_assigns(next_socket)}

      {:unknown_command, cmd} when submit_mode != :steer ->
        {:noreply,
         assign(socket,
           error_banner: "Unknown command #{cmd} · type / for commands",
           info_banner: nil,
           composer_text: raw_text
         )}

      {:user_shell, shell_cmd, context_mode} when submit_mode != :steer ->
        Commands.execute_user_shell(socket, shell_cmd, context_mode, request_id)

      {:message, clean_text} ->
        {tag, next_socket} = Composer.submit_message(socket, clean_text, submit_mode, request_id)
        {tag, State.sync_derived_assigns(next_socket)}

      _ ->
        {tag, next_socket} = Composer.submit_message(socket, text, submit_mode, request_id)
        {tag, State.sync_derived_assigns(next_socket)}
    end
  end

  defp completion_fallback_cwd(kind, session, picker_path) do
    cond do
      kind == "picker_directory" and is_binary(picker_path) and
          String.starts_with?(picker_path, "/") ->
        picker_path

      not is_nil(session) and session.cwd_exists and is_binary(session.cwd) and
          String.starts_with?(session.cwd, "/") ->
        session.cwd

      is_binary(picker_path) and String.starts_with?(picker_path, "/") ->
        picker_path

      true ->
        "/"
    end
  end

  defp apply_catalog_session_update(socket, updated) do
    normalized = CatalogState.normalize_session(updated)

    socket =
      if normalized.session_id == socket.assigns.session_id do
        assign(socket,
          session: normalized,
          page_title: PageTitle.session(normalized, normalized.session_id),
          error_banner: nil
        )
      else
        assign(socket, :error_banner, nil)
      end

    State.apply_session_to_catalog(socket, normalized)
  end
end
