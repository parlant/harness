defmodule HWeb.SessionLive.State do
  @moduledoc """
  Session detail, catalog subscription, conversation transcript stream reduction,
  turn-step tree projection, scoped lifecycle resets, and derived assign
  synchronization for `HWeb.SessionLive`.
  """

  use HWeb, :verified_routes

  import Phoenix.Component, only: [assign: 2, assign: 3]

  import Phoenix.LiveView,
    only: [
      connected?: 1,
      push_navigate: 2,
      put_flash: 3,
      stream: 4,
      stream_delete: 3,
      stream_insert: 4
    ]

  alias HWeb.{
    AgentSettings,
    Backend,
    CatalogState,
    Extensions,
    InboxFilter,
    PageTitle,
    SessionTree,
    Transcript
  }

  alias HWeb.SessionLive.{
    AgentModal,
    Composer,
    DirectoryPicker,
    FolderNav,
    TreeState,
    UsageDisplay,
    Workbench
  }

  @doc "Trims a binary string, returning `nil` when blank or non-binary."
  @spec non_empty(term()) :: String.t() | nil
  def non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  def non_empty(_), do: nil

  @doc "Puts `{key, val}` into `map` unless `val` is `nil`."
  @spec maybe_put(map(), term(), term()) :: map()
  def maybe_put(map, _key, nil) when is_map(map), do: map
  def maybe_put(map, key, val) when is_map(map), do: Map.put(map, key, val)

  @doc "Formats backend error tuples and atoms into user-facing banner messages."
  @spec format_error(term()) :: String.t()
  def format_error({:bad_request, msg}), do: msg
  def format_error({:conflict, msg}), do: msg
  def format_error(:not_found), do: "Not found"
  def format_error(:workspace_unavailable), do: "Workspace environment is unavailable."
  def format_error(:harness_unavailable), do: "Harness profile is unavailable."
  def format_error(other), do: inspect(other)

  @doc "Returns ordered built-in and extension sidebar items."
  @spec ordered_sidebar_items() :: [map()]
  def ordered_sidebar_items do
    builtins = [
      %{id: "session-agent", kind: :builtin},
      %{id: "session-meta", kind: :builtin},
      %{id: "session-lineage", kind: :builtin},
      %{id: "session-tags", kind: :builtin},
      %{id: "session-conversations", kind: :builtin},
      %{id: "session-inbox-switcher", kind: :builtin}
    ]

    Extensions.order_sidebar_items(builtins, Extensions.sidebar_items())
  end

  @doc "Formats token usage (`input` / `output`) with `k`/`m` compact suffixes, or `nil` when zero."
  @spec usage_summary(term()) :: String.t() | nil
  def usage_summary(usage) when is_map(usage) do
    input = usage["input_tokens"] || usage["input"] || 0
    output = usage["output_tokens"] || usage["output"] || 0
    total = usage["total_tokens"] || input + output

    if total == 0 and input == 0 and output == 0 do
      nil
    else
      "tokens: #{compact_token_count(input)} in / #{compact_token_count(output)} out"
    end
  end

  def usage_summary(_), do: nil

  @doc "Formats extension status namespaces and sorted `k=v` pairs into a single-line summary."
  @spec format_extension_status_summary(term()) :: String.t()
  def format_extension_status_summary(%{"extensions" => extensions})
      when is_map(extensions) and map_size(extensions) > 0 do
    extensions
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join(" · ", fn {ns, data} ->
      details =
        if is_map(data) do
          data
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v}" end)
        else
          inspect(data)
        end

      if details == "", do: ns, else: "#{ns} (#{details})"
    end)
  end

  def format_extension_status_summary(_), do: ""

  @doc "Maps raw turn-step entry kinds to compact tree badge labels."
  @spec tree_kind_label(String.t()) :: String.t()
  def tree_kind_label("user"), do: "user"
  def tree_kind_label("assistant"), do: "assistant"
  def tree_kind_label("tool_result"), do: "tool"
  def tree_kind_label("user_shell"), do: "shell"
  def tree_kind_label("compaction"), do: "compact"
  def tree_kind_label(other), do: other

  @doc """
  Assigns `models`, `model_groups`, and `completion_metadata_json`, re-streaming
  existing subagent cards when `model_groups` changes.
  """
  @spec assign_model_groups(Phoenix.LiveView.Socket.t(), [map()]) ::
          Phoenix.LiveView.Socket.t()
  def assign_model_groups(socket, models) when is_list(models) do
    previous_groups = Map.get(socket.assigns, :model_groups)
    groups = Enum.group_by(models, & &1.provider)

    socket =
      assign(socket,
        models: models,
        model_groups: groups,
        completion_metadata_json: Composer.completion_metadata_json(groups)
      )

    if not is_nil(previous_groups) and previous_groups != groups do
      restream_subagent_rows(socket)
    else
      socket
    end
  end

  @doc """
  Atomically resets all session-scoped and conversation-scoped ephemeral UI state
  when navigating to a different `session_id`, then loads `session_id` (`url_cid`).
  """
  @spec reset_for_session_switch(Phoenix.LiveView.Socket.t(), String.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def reset_for_session_switch(socket, session_id, url_cid) when is_binary(session_id) do
    cid = url_cid || "1"

    socket
    |> unsubscribe_current()
    |> Composer.reset_composer()
    |> assign(
      session_id: session_id,
      conversation_id: cid,
      session: nil,
      session_parent: nil,
      conversations: [],
      tasks: [],
      folder_nav: %FolderNav{},
      agent_modal: %AgentModal{},
      picker: %DirectoryPicker{},
      tree: TreeState.new(cid),
      fork_edit: nil,
      error_banner: nil,
      info_banner: nil,
      tag_error: nil,
      cwd_missing?: false,
      running_context: %{},
      workspace: H.WorkspaceLayout.default(),
      artifacts: %{},
      has_visible_message?: false,
      show_running_context_override: nil,
      extension_status: nil,
      extension_status_loaded?: false,
      transcript: Transcript.new(session_id: session_id, conversation_id: cid),
      cursor_seq: nil,
      ephemeral_live: %{},
      tail_activity: nil,
      inbox: [],
      agent: %{},
      usage: %{},
      turn_metrics: [],
      before_entry_id: nil,
      has_more: false,
      run_active?: false
    )
    |> load_initial(session_id, url_cid)
  end

  @doc """
  Atomically resets conversation-scoped ephemeral UI state when switching to a
  different conversation branch `cid` within the same session, loads `cid`, and
  recomputes `open_reply_by_default?`.
  """
  @spec reset_for_conversation_switch(Phoenix.LiveView.Socket.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def reset_for_conversation_switch(%{assigns: %{conversation_id: cid}} = socket, cid) do
    recompute_catalog_assigns(socket)
  end

  def reset_for_conversation_switch(socket, cid) when is_binary(cid) do
    sid = socket.assigns.session_id
    %AgentModal{} = agent_modal = socket.assigns.agent_modal
    %TreeState{} = tree = socket.assigns.tree

    socket
    |> unsubscribe_current()
    |> Composer.reset_composer()
    |> assign(
      conversation_id: cid,
      agent_modal: %AgentModal{agent_modal | provider_filter: nil},
      tree: %TreeState{tree | error: nil},
      fork_edit: nil,
      error_banner: nil,
      info_banner: nil,
      extension_status: nil,
      extension_status_loaded?: false,
      running_context: %{},
      has_visible_message?: false,
      show_running_context_override: nil
    )
    |> recompute_tree_view()
    |> recompute_catalog_assigns()
    |> load_conversation(sid, cid)
    |> sync_open_reply_default()
  end

  @doc "Re-streams the active transcript entries (for example when Inbox query params change)."
  @spec restream_entries(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def restream_entries(socket) do
    if connected?(socket) do
      resnapshot(socket)
    else
      load_disconnected_entries(socket, socket.assigns.session_id, socket.assigns.conversation_id)
    end
  end

  @doc "Subscribes to (or snapshots) the session catalog and computes folder/inbox assigns."
  @spec load_catalog(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_catalog(socket) do
    if connected?(socket) do
      case Backend.subscribe_sessions(self()) do
        {:ok, {:snapshot, seq, json_bin}} ->
          case CatalogState.apply_snapshot(CatalogState.new(), seq, json_bin) do
            {:ok, catalog} ->
              socket
              |> assign_catalog(catalog)
              |> assign(:catalog_subscribed?, true)
              |> recompute_catalog_assigns()

            {:error, _} ->
              assign(socket, :catalog_subscribed?, true)
          end

        _ ->
          load_catalog_disconnected(socket)
      end
    else
      socket
    end
  end

  @doc "Applies a live `{:catalog_frame, seq, json_bin}` event to the socket."
  @spec apply_catalog_frame(Phoenix.LiveView.Socket.t(), non_neg_integer(), binary()) ::
          Phoenix.LiveView.Socket.t()
  def apply_catalog_frame(socket, seq, json_bin) do
    case CatalogState.apply_frame(socket.assigns.catalog, seq, json_bin) do
      {:ok, next_catalog} ->
        socket
        |> assign_catalog(next_catalog)
        |> sync_current_session_from_catalog()
        |> recompute_catalog_assigns()

      :stale ->
        socket

      {:error, _reason} ->
        load_catalog(socket)
    end
  end

  @doc "Upserts `raw_session` into the local catalog state via `CatalogState.upsert_session/2` and recomputes derived assigns."
  @spec apply_session_to_catalog(Phoenix.LiveView.Socket.t(), map()) ::
          Phoenix.LiveView.Socket.t()
  def apply_session_to_catalog(socket, raw_session) when is_map(raw_session) do
    next_catalog = CatalogState.upsert_session(socket.assigns.catalog, raw_session)

    socket
    |> assign_catalog(next_catalog)
    |> recompute_catalog_assigns()
  end

  @doc "Persists updated session `tags` via `Backend.triage_session/2`."
  @spec save_session_tags(Phoenix.LiveView.Socket.t(), [String.t()]) ::
          {:ok | :error, Phoenix.LiveView.Socket.t()}
  def save_session_tags(socket, tags) when is_list(tags) do
    if tags == socket.assigns.session_tags do
      {:ok, assign(socket, :tag_error, nil)}
    else
      case Backend.triage_session(socket.assigns.session_id, %{"tags" => tags}) do
        {:ok, %{session: updated}} ->
          {:ok, socket |> assign(tag_error: nil) |> apply_session_to_catalog(updated)}

        {:error, reason} ->
          {:error, assign(socket, :tag_error, format_error(reason))}
      end
    end
  end

  @doc "Loads session detail, subscribes to the target conversation, and initializes recovery UI if needed."
  @spec load_initial(Phoenix.LiveView.Socket.t(), String.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def load_initial(socket, session_id, cid) do
    case Backend.get_session_detail(session_id) do
      {:ok, detail} ->
        session = CatalogState.normalize_session(detail.session)
        cid = cid || CatalogState.resume_conversation_id(session)
        cwd_missing? = session.status != "archived" and not session.cwd_exists

        socket =
          socket
          |> assign_session_detail(%{detail | session: session})
          |> assign(
            conversation_id: cid,
            cwd_missing?: cwd_missing?,
            picker: %DirectoryPicker{}
          )
          |> recompute_tree_view()
          |> load_conversation(session_id, cid)
          |> recompute_catalog_assigns()
          |> sync_open_reply_default()

        if cwd_missing? do
          DirectoryPicker.init_directory_picker(socket, session)
        else
          socket
        end

      {:error, :not_found} ->
        redirect_with_error(socket, "Session not found.")

      {:error, {:quarantined, reason}} ->
        redirect_with_error(socket, "Session quarantined: #{inspect(reason)}")

      {:error, :workspace_unavailable} ->
        redirect_with_error(socket, "Session workspace environment is currently unavailable.")

      {:error, :harness_unavailable} ->
        redirect_with_error(socket, "Session harness profile is currently unavailable.")

      {:error, reason} ->
        redirect_with_error(socket, "Unable to open session: #{format_error(reason)}")
    end
  end

  @doc "Reloads session detail (`session`, `conversations`, `tasks`) from the backend."
  @spec refresh_detail(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_detail(socket) do
    case Backend.get_session_detail(socket.assigns.session_id) do
      {:ok, detail} -> assign_session_detail(socket, detail)
      _ -> socket
    end
  end

  @doc "Applies a fetched `get_session_detail/1` map to socket assigns."
  @spec assign_session_detail(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def assign_session_detail(socket, detail) do
    %{catalog: catalog, session_id: sid} = socket.assigns
    session = CatalogState.normalize_session(detail.session)

    socket
    |> assign(
      page_title: PageTitle.session(session, sid),
      session: session,
      session_parent: resolve_session_parent(session, catalog, sid),
      conversations: detail.conversations,
      tasks: detail.tasks
    )
    |> sync_derived_assigns()
  end

  @doc "Fetches the current conversation's extension status map from the backend."
  @spec refresh_extension_status(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_extension_status(socket) do
    status =
      case Backend.get_extension_status(socket.assigns.session_id, socket.assigns.conversation_id) do
        {:ok, map} when is_map(map) -> map
        _ -> nil
      end

    socket
    |> assign(extension_status: status, extension_status_loaded?: true)
    |> sync_derived_assigns()
  end

  @doc "Loads and subscribes to conversation `cid` of `session_id`."
  @spec load_conversation(Phoenix.LiveView.Socket.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def load_conversation(socket, session_id, cid) do
    socket = assign(socket, :tool_inspection, nil)

    if connected?(socket) do
      subscribe_and_apply(socket, session_id, cid)
    else
      load_disconnected_entries(socket, session_id, cid)
    end
  end

  @doc "Re-subscribes and resets transcript state after a commit sequence gap."
  @spec resnapshot(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def resnapshot(socket) do
    subscribe_and_apply(socket, socket.assigns.session_id, socket.assigns.conversation_id)
  end

  @doc "Unsubscribes from the currently subscribed conversation stream, if any."
  @spec unsubscribe_current(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def unsubscribe_current(socket) do
    sid = socket.assigns[:session_id]
    cid = socket.assigns[:subscribed_cid]

    if not is_nil(sid) and not is_nil(cid) do
      Backend.unsubscribe_conversation(sid, cid)
      assign(socket, :subscribed_cid, nil)
    else
      socket
    end
  end

  @doc "Applies a live `{:commit_frame, seq, json}` event, resnapshotting on sequence gaps."
  @spec apply_commit_frame(Phoenix.LiveView.Socket.t(), binary()) :: Phoenix.LiveView.Socket.t()
  def apply_commit_frame(socket, json) do
    case Transcript.apply_commit(socket.assigns.transcript, json) do
      {:ok, [], next_t} ->
        apply_empty_rows_commit(socket, next_t)

      {:ok, rows, next_t} ->
        socket
        |> stream_transcript_rows(rows, next_t)
        |> apply_transcript(next_t)

      {:stale, _t} ->
        socket

      {:gap, _t} ->
        resnapshot(socket)

      {:error, _reason} ->
        resnapshot(socket)
    end
  end

  @doc "Applies a live `{:ephemeral_frame, json}` event to the live region and subagent cards."
  @spec apply_ephemeral_frame(Phoenix.LiveView.Socket.t(), binary()) ::
          Phoenix.LiveView.Socket.t()
  def apply_ephemeral_frame(socket, json) do
    case Transcript.apply_ephemeral(socket.assigns.transcript, json) do
      {:ok, next_t} ->
        live = Map.get(next_t.reducer.docs, "live") || %{}

        socket
        |> stream_transcript_rows([], next_t)
        |> assign(
          transcript: next_t,
          ephemeral_live: live,
          run_active?: Transcript.run_active?(live)
        )
        |> sync_derived_assigns()

      :ignored ->
        socket

      {:error, _reason} ->
        socket
    end
  end

  @doc "Prepends an older page of 50 transcript entries before `before_entry_id`."
  @spec load_earlier(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_earlier(socket) do
    cursor = socket.assigns.before_entry_id

    if is_nil(cursor) do
      socket
    else
      sid = socket.assigns.session_id
      cid = socket.assigns.conversation_id

      case Backend.scan_entries(sid, cid, %{"order" => "desc", "cursor" => cursor, "limit" => 50}) do
        {:ok, %{items: items, next_cursor: next_cursor}} ->
          {rows, next_t} =
            Transcript.prepend_older_page(socket.assigns.transcript, items, next_cursor)

          socket
          |> stream_transcript_rows(Enum.reverse(rows), next_t, at: 0)
          |> apply_transcript(next_t)

        {:error, reason} ->
          assign(socket, :error_banner, format_error(reason))
      end
    end
  end

  @doc "Fetches a single normalized transcript entry by ID for on-demand tool inspection."
  @spec fetch_transcript_entry(String.t(), String.t(), String.t() | nil) :: map() | nil
  def fetch_transcript_entry(session_id, cid, entry_id_str) when is_binary(entry_id_str) do
    with {id, ""} when id > 0 <- Integer.parse(entry_id_str),
         {:ok, %{items: [entry]}} <-
           Backend.scan_entries(session_id, cid, %{
             "order" => "desc",
             "cursor" => Integer.to_string(id + 1),
             "limit" => 1
           }),
         %{"id" => ^entry_id_str} = normalized <- Transcript.normalize_entry(entry) do
      normalized
    else
      _ -> nil
    end
  end

  def fetch_transcript_entry(_session_id, _cid, _entry_id), do: nil

  @doc "Fetches the turn-step session tree from the backend and updates `tree`."
  @spec load_session_tree(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def load_session_tree(socket) do
    %TreeState{} = tree = socket.assigns.tree

    case Backend.get_session_tree(socket.assigns.session_id) do
      {:ok, raw_tree} ->
        socket
        |> assign(:tree, %TreeState{tree | raw: raw_tree, error: nil})
        |> recompute_tree_view()

      {:error, reason} ->
        assign(socket, :tree, %TreeState{tree | error: format_error(reason)})
    end
  end

  @doc "Recomputes `tree.view` from `tree.raw`, `tree.filter`, `tree.query`, and `tree.folded_ids`."
  @spec recompute_tree_view(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def recompute_tree_view(socket) do
    %TreeState{} = tree = socket.assigns.tree

    view =
      SessionTree.project(tree.raw,
        current_conversation_id: socket.assigns.conversation_id,
        filter: tree.filter,
        query: tree.query,
        folded_ids: tree.folded_ids
      )

    assign(socket, :tree, %TreeState{tree | view: view})
  end

  @doc "Recomputes folder peer sessions, inbox prev/next carets, parent lineage, and derived view assigns."
  @spec recompute_catalog_assigns(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def recompute_catalog_assigns(socket) do
    %{
      catalog: catalog,
      inbox_filter: filter,
      session_id: sid,
      folder_nav: %FolderNav{} = folder_nav
    } = socket.assigns

    current = catalog.by_id[sid] || socket.assigns.session

    current_root =
      if not is_nil(current) and CatalogState.subsession?(current) do
        case CatalogState.ancestor_root_id(current, catalog.by_id) do
          nil -> current
          root_id -> catalog.by_id[root_id] || current
        end
      else
        current
      end

    workspace = if current_root, do: {current_root.env_id, current_root.cwd}
    include_subsessions? = folder_nav.show_subsessions?

    visible_roots =
      Enum.filter(catalog.sessions, fn s ->
        CatalogState.root_session?(s) and workspace == {s.env_id, s.cwd} and
          (s.session_id == sid or
             (not is_nil(current_root) and s.session_id == current_root.session_id) or
             not s.archived)
      end)

    visible_root_ids = MapSet.new(visible_roots, & &1.session_id)

    visible_subsessions =
      Enum.filter(catalog.sessions, fn s ->
        CatalogState.subsession?(s) and (s.session_id == sid or not s.archived) and
          case CatalogState.ancestor_root_id(s, catalog.by_id) do
            nil -> s.session_id == sid
            root_id -> MapSet.member?(visible_root_ids, root_id)
          end
      end)

    folder_sessions = visible_roots ++ visible_subsessions

    folder_groups =
      CatalogState.group_by_workspace(folder_sessions, include_subsessions: include_subsessions?)

    neighbors =
      if socket.assigns.from_inbox? do
        opts = [include_subsessions: filter.subsessions]

        filter
        |> InboxFilter.scope(catalog.sessions)
        |> CatalogState.filter_sessions(filter.mode, "", opts)
        |> CatalogState.group_by_workspace(opts)
        |> Enum.flat_map(&inbox_order(&1.sessions))
        |> inbox_neighbors(sid)
      end

    next_folder_nav = %FolderNav{
      folder_nav
      | groups: folder_groups,
        filter: %InboxFilter{workspace: workspace, subsessions: include_subsessions?},
        subsessions_count: CatalogState.subsession_count(folder_sessions),
        inbox_neighbors: neighbors
    }

    socket
    |> assign(
      page_title: PageTitle.session(socket.assigns.session, sid),
      folder_nav: next_folder_nav,
      session_parent: resolve_session_parent(socket.assigns.session, catalog, sid)
    )
    |> sync_derived_assigns()
  end

  @doc "Recomputes all derived view assigns so HEEx templates track explicit `@assign` keys."
  @spec sync_derived_assigns(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def sync_derived_assigns(socket) do
    a = socket.assigns

    profile =
      AgentSettings.profile(
        a.session,
        AgentSettings.cwd_status(a.cwd_missing?),
        a.model_groups,
        a.agent_modal.provider_filter,
        a.agent
      )

    context_md =
      case a.running_context do
        %{"markdown" => md} when is_binary(md) and md != "" -> md
        _ -> nil
      end

    show_context_pane? =
      cond do
        is_nil(context_md) -> false
        is_boolean(a.show_running_context_override) -> a.show_running_context_override
        true -> not a.has_visible_message?
      end

    tags = Map.get(a.catalog.by_id[a.session_id] || a.session || %{}, :tags, [])
    workspace = Map.get(a, :workspace) || H.WorkspaceLayout.default()

    pane_titles =
      if Map.get(a, :embedded_pane?, false) do
        %{}
      else
        Workbench.pane_titles(
          workspace,
          a.catalog.by_id,
          a.session,
          {a.session_id, a.conversation_id}
        )
      end

    assign(socket,
      profile: profile,
      running_context_md: context_md,
      show_running_context_pane?: show_context_pane?,
      session_tags: tags,
      sidebar_context: build_sidebar_context(a),
      pane_titles: pane_titles,
      selected_preview_path: Workbench.selected_preview_path(workspace, a.review_file),
      usage_summary: usage_summary(a.usage),
      usage_details: UsageDisplay.details(a.usage),
      extension_status_summary: format_extension_status_summary(a.extension_status),
      composer_destination:
        Composer.composer_destination(a.session_id, a.conversation_id, a.fork_edit),
      empty_root_session?: Composer.empty_root_session?(socket),
      close_review_path:
        InboxFilter.session_path(
          a.session_id,
          a.inbox_filter,
          a.from_inbox?,
          a.conversation_id,
          nil
        ),
      review_link_fn:
        build_review_link_fn(a.session_id, a.inbox_filter, a.from_inbox?, a.conversation_id),
      can_fork_entries?: not is_nil(a.session) and a.session.status != "archived"
    )
  end

  @doc "Refreshes `AGENTS.md` and Codex credits metadata for the Agent settings pane."
  @spec hydrate_agent_modal(Phoenix.LiveView.Socket.t(), keyword()) :: Phoenix.LiveView.Socket.t()
  def hydrate_agent_modal(socket, opts \\ []) do
    %AgentModal{} = current_modal = socket.assigns.agent_modal

    agents =
      case socket.assigns.session do
        %{status: "archived"} -> nil
        %{env_id: env_id, cwd: cwd} -> AgentSettings.load_agents(env_id || "host", cwd)
        _ -> nil
      end

    codex_credits =
      case socket.assigns.session do
        %{status: "archived"} -> nil
        _ -> AgentSettings.load_codex_credits()
      end

    tab = Keyword.get(opts, :tab, current_modal.tab)

    modal = %AgentModal{
      current_modal
      | tab: tab,
        agents_file: agents,
        codex_credits: codex_credits
    }

    socket
    |> assign(:agent_modal, modal)
    |> assign_model_groups(Backend.list_models())
    |> sync_derived_assigns()
  end

  defp build_sidebar_context(a) do
    %{
      session_id: a.session_id,
      conversation_id: a.conversation_id,
      session: a.session,
      session_parent: a.session_parent,
      cursor_seq: a.cursor_seq,
      agent: a.agent,
      usage: a.usage,
      turn_metrics: a.turn_metrics,
      extension_status: a.extension_status,
      run_active?: a.run_active?,
      conversations: a.conversations,
      tasks: a.tasks
    }
  end

  defp build_review_link_fn(session_id, inbox_filter, from_inbox?, conversation_id) do
    fn file ->
      InboxFilter.session_path(session_id, inbox_filter, from_inbox?, conversation_id, file)
    end
  end

  defp sync_open_reply_default(socket) do
    empty_transcript? = MapSet.size(socket.assigns.transcript.reducer.entry_ids) == 0
    assign(socket, :open_reply_by_default?, empty_transcript?)
  end

  defp restream_subagent_rows(socket) do
    case Map.get(socket.assigns, :transcript) do
      %Transcript{subagent_rows: rows} when map_size(rows) > 0 ->
        Enum.reduce(rows, socket, fn {_id, row}, acc ->
          stream_insert(acc, :entries, row, update_only: true)
        end)

      _ ->
        socket
    end
  end

  defp load_catalog_disconnected(socket) do
    case Backend.list_sessions(%{}) do
      {:ok, sessions} ->
        socket
        |> assign_catalog(CatalogState.from_list(sessions))
        |> recompute_catalog_assigns()

      _ ->
        recompute_catalog_assigns(socket)
    end
  end

  defp inbox_order(sessions), do: Enum.flat_map(sessions, &[&1 | inbox_order(&1.children)])

  defp inbox_neighbors(sessions, sid) do
    case Enum.split_while(sessions, &(&1.session_id != sid)) do
      {before, [_current | after_current]} ->
        %{previous: List.last(before), next: List.first(after_current)}

      _ ->
        nil
    end
  end

  # Streams don't retain rendered rows. Reinsert only changed cards, and drop
  # a provisional result-only card if its earlier call is loaded later.
  defp stream_transcript_rows(socket, rows, transcript, opts \\ [])

  defp stream_transcript_rows(socket, rows, transcript, opts) when is_list(opts) do
    before = socket.assigns.transcript.subagent_rows
    current = transcript.subagent_rows

    case {before, current} do
      {same, same} ->
        stream(socket, :entries, rows, opts)

      _ ->
        before
        |> Enum.reduce(socket, fn {id, previous}, acc ->
          case Map.fetch(current, id) do
            :error -> stream_delete(acc, :entries, previous)
            {:ok, ^previous} -> acc
            {:ok, row} -> stream_insert(acc, :entries, row, update_only: true)
          end
        end)
        |> stream(:entries, rows, opts)
    end
  end

  defp assign_catalog(socket, catalog) do
    previous = socket.assigns.catalog.by_id
    socket = assign(socket, :catalog, catalog)
    sid = socket.assigns.session_id

    socket =
      case {socket.assigns.session, catalog.by_id[sid]} do
        {%{status: status} = session, %{title: title}} when status != "archived" ->
          # Don't overwrite a fresher detail read on unrelated catalog updates.
          if title != get_in(previous, [sid, :title]),
            do:
              assign(socket, :session, CatalogState.normalize_session(%{session | title: title})),
            else: socket

        _ ->
          socket
      end

    Enum.reduce(socket.assigns.transcript.subagent_rows, socket, fn {_, row}, acc ->
      child_id = row["subagent"].child_id
      old = previous[child_id]
      new = catalog.by_id[child_id]

      if (old && {old.title, old.attention}) != (new && {new.title, new.attention}) do
        stream_insert(acc, :entries, row, update_only: true)
      else
        acc
      end
    end)
  end

  defp sync_current_session_from_catalog(socket) do
    case {socket.assigns.session,
          Map.get(socket.assigns.catalog.by_id, socket.assigns.session_id)} do
      {%{status: status} = current, %{session_id: _} = from_cat} when status != "archived" ->
        updated =
          current
          |> Map.put(:harness_id, from_cat.harness_id)
          |> Map.put(:needs_attention, from_cat.needs_attention)
          |> Map.put(:branches, from_cat.branches)
          |> Map.put(:archived, from_cat.archived)
          |> Map.put(:attention, from_cat.attention)
          |> Map.put(:cwd_exists, from_cat.cwd_exists)
          |> Map.put(:loaded, from_cat.loaded)
          |> CatalogState.normalize_session()

        assign(socket, :session, updated)

      _ ->
        socket
    end
  end

  defp apply_empty_rows_commit(socket, next_t) do
    compact =
      next_t
      |> Transcript.compact_assigns()
      |> Map.delete(:committed_docs)

    subagent_changed? = socket.assigns.transcript.subagent_rows != next_t.subagent_rows

    if not subagent_changed? and workspace_echo_only?(socket.assigns, compact) do
      assign(socket, transcript: next_t, cursor_seq: compact.cursor_seq)
    else
      socket
      |> stream_transcript_rows([], next_t)
      |> apply_transcript(next_t)
    end
  end

  defp workspace_echo_only?(current, compact) do
    Enum.all?(compact, fn
      {:cursor_seq, _seq} -> true
      {key, val} -> Map.get(current, key) == val
    end)
  end

  defp apply_transcript(socket, transcript) do
    prev_ws = Map.get(socket.assigns, :workspace)

    assigns =
      transcript
      |> Transcript.compact_assigns()
      |> Map.delete(:committed_docs)

    model_changed? = socket.assigns.agent["model"] != assigns.agent["model"]

    socket =
      if model_changed? do
        %AgentModal{} = agent_modal = socket.assigns.agent_modal
        assign(socket, :agent_modal, %AgentModal{agent_modal | provider_filter: nil})
      else
        socket
      end

    socket =
      socket
      |> assign(:transcript, transcript)
      |> assign(assigns)
      |> sync_derived_assigns()
      |> sync_open_reply_default()
      |> Workbench.maybe_restream_primary_chat(prev_ws, assigns[:workspace])

    if connected?(socket) and
         (model_changed? or not Map.get(socket.assigns, :extension_status_loaded?, false)) do
      refresh_extension_status(socket)
    else
      socket
    end
  end

  defp redirect_with_error(%{assigns: %{embedded_pane?: true}} = socket, message) do
    assign(socket, :error_banner, message)
  end

  defp redirect_with_error(socket, message) do
    dest =
      if socket.assigns.from_inbox?,
        do: InboxFilter.inbox_path(socket.assigns.inbox_filter),
        else: ~p"/"

    socket
    |> put_flash(:error, message)
    |> push_navigate(to: dest)
  end

  defp subscribe_and_apply(socket, session_id, cid) do
    case Backend.subscribe_conversation(session_id, cid, self(), nil) do
      {:ok, {:snapshot, _seq, bin}} ->
        t0 = Transcript.new(session_id: session_id, conversation_id: cid)

        case Transcript.apply_snapshot(t0, bin) do
          {:ok, entries, next_t} ->
            socket
            |> assign(subscribed_cid: cid, error_banner: nil)
            |> apply_transcript(next_t)
            |> maybe_hydrate_open_utility_panes()
            |> stream(:entries, entries, reset: true)

          {:error, reason} ->
            assign(socket, :error_banner, format_error(reason))
        end

      {:ok, {:replay, _frames}} ->
        load_disconnected_entries(socket, session_id, cid)

      {:error, reason} ->
        assign(socket, :error_banner, format_error(reason))
    end
  end

  defp maybe_hydrate_open_utility_panes(%{assigns: %{embedded_pane?: true}} = socket), do: socket

  defp maybe_hydrate_open_utility_panes(socket) do
    panes = get_in(socket.assigns, [:workspace, "panes"]) || %{}
    kinds = panes |> Map.values() |> Enum.map(& &1["kind"])

    socket =
      if "session_tree" in kinds and is_nil(socket.assigns.tree.raw) do
        load_session_tree(socket)
      else
        socket
      end

    if "agent_settings" in kinds do
      hydrate_agent_modal(socket)
    else
      socket
    end
  end

  defp load_disconnected_entries(socket, session_id, cid) do
    case Backend.scan_entries(session_id, cid, %{"order" => "desc", "limit" => 50}) do
      {:ok, %{items: items, next_cursor: next_cursor}} ->
        {rows, next_t} =
          Transcript.prepend_older_page(
            Transcript.new(session_id: session_id, conversation_id: cid),
            items,
            next_cursor
          )

        socket
        |> apply_transcript(next_t)
        |> stream(:entries, rows, reset: true)

      {:error, reason} ->
        socket
        |> assign(:error_banner, format_error(reason))
        |> stream(:entries, [], reset: true)
    end
  end

  defp resolve_session_parent(session, catalog, session_id) do
    raw_parent =
      cond do
        is_map(session) and not is_nil(Map.get(session, :parent)) ->
          session.parent

        is_map(catalog) ->
          case Map.get(catalog.by_id, session_id) do
            %{parent: parent} when not is_nil(parent) -> parent
            _ -> nil
          end

        true ->
          nil
      end

    CatalogState.normalize_parent(raw_parent)
  end

  defp compact_token_count(n) when n >= 1_000_000, do: "#{div(n, 1_000_000)}m"
  defp compact_token_count(n) when n >= 1_000, do: "#{div(n, 1_000)}k"
  defp compact_token_count(n), do: to_string(n)
end
