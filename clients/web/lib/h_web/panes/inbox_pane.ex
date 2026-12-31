defmodule HWeb.Panes.InboxPane do
  @moduledoc """
  Stateless function component rendering the modular `"inbox"` (`"Sessions"`)
  workbench pane in `HWeb.SessionLive` and `HWeb.PaneLive`.

  Defaults to `"scope" => "folder"`, `"mode" => "all"` (prefiltered to the
  current session's root folder), and allows switching between `"This folder"`
  and `"All folders"`, triage modes (`"all"`, `"inbox"`, `"attention"`), and
  subsession visibility via `"wb_inbox_pane_param"` events.
  """

  use HWeb, :html

  alias HWeb.{CatalogState, InboxComponents, InboxFilter}
  alias HWeb.SessionLive.FolderNav

  @valid_scopes ~w(folder all)
  @valid_modes ~w(all inbox attention running archived)

  attr :pane, :map, required: true
  attr :catalog, :map, required: true
  attr :session, :map, default: nil
  attr :session_id, :string, required: true
  attr :folder_nav, FolderNav, required: true
  attr :cwd_missing?, :boolean, default: false
  attr :open_pane_event, :string, default: nil

  def inbox_pane(assigns) do
    pane = assigns.pane
    pane_id = pane["id"] || "inbox"
    primary? = pane_id == "inbox"
    dom_id = dom_safe_id(pane_id)
    params = pane["params"] || %{}

    scope = normalize_scope(params["scope"])
    mode = normalize_mode(params["mode"])
    subsessions? = resolve_subsessions(params, assigns.folder_nav)

    {groups, subsessions_count, effective_filter} =
      project_sessions(
        assigns.catalog,
        assigns.session,
        assigns.session_id,
        %{scope: scope, mode: mode, subsessions?: subsessions?}
      )

    can_create_new? = not is_nil(assigns.session) and not assigns.cwd_missing?

    assigns =
      assign(assigns,
        pane_id: pane_id,
        primary?: primary?,
        container_id: if(primary?, do: "session-inbox-switcher", else: "wb-inbox-" <> dom_id),
        tree_id: if(primary?, do: "session-sidebar-inbox-tree", else: "wb-inbox-tree-" <> dom_id),
        subsessions_btn_id:
          if(primary?,
            do: "session-sidebar-subsessions-toggle",
            else: "wb-inbox-subsessions-" <> dom_id
          ),
        dom_id: dom_id,
        scope: scope,
        mode: mode,
        subsessions?: subsessions?,
        subsessions_count: subsessions_count,
        groups: groups,
        effective_filter: effective_filter,
        can_create_new?: can_create_new?,
        empty_message: empty_message(scope, mode)
      )

    ~H"""
    <div
      id={@container_id}
      class="wb-inbox-pane"
      data-inbox-scope={@scope}
      data-inbox-mode={@mode}
    >
      <div class="wb-inbox-toolbar">
        <div class="wb-inbox-pill-group" role="group" aria-label="Session scope">
          <button
            id={@dom_id <> "-scope-folder"}
            type="button"
            class={["inbox-pill inbox-pill-xs", @scope == "folder" && "is-active"]}
            aria-pressed={to_string(@scope == "folder")}
            phx-click="wb_inbox_pane_param"
            phx-value-pane_id={@pane_id}
            phx-value-scope="folder"
          >
            This folder
          </button>
          <button
            id={@dom_id <> "-scope-all"}
            type="button"
            class={["inbox-pill inbox-pill-xs", @scope == "all" && "is-active"]}
            aria-pressed={to_string(@scope == "all")}
            phx-click="wb_inbox_pane_param"
            phx-value-pane_id={@pane_id}
            phx-value-scope="all"
          >
            All folders
          </button>
        </div>

        <button
          :if={@scope == "folder" and @can_create_new?}
          id={@dom_id <> "-new-session"}
          type="button"
          class="btn btn-xs wb-inbox-new-btn"
          phx-click="new_session"
          title="Start a new session in this folder"
        >
          + New
        </button>
      </div>

      <div class="wb-inbox-toolbar wb-inbox-mode-row">
        <div class="wb-inbox-pill-group" role="tablist" aria-label="Session filter">
          <button
            id={@dom_id <> "-mode-all"}
            type="button"
            role="tab"
            class={["inbox-pill inbox-pill-xs", @mode == "all" && "is-active"]}
            aria-selected={to_string(@mode == "all")}
            phx-click="wb_inbox_pane_param"
            phx-value-pane_id={@pane_id}
            phx-value-mode="all"
          >
            All
          </button>
          <button
            id={@dom_id <> "-mode-inbox"}
            type="button"
            role="tab"
            class={["inbox-pill inbox-pill-xs", @mode == "inbox" && "is-active"]}
            aria-selected={to_string(@mode == "inbox")}
            phx-click="wb_inbox_pane_param"
            phx-value-pane_id={@pane_id}
            phx-value-mode="inbox"
          >
            Inbox
          </button>
          <button
            id={@dom_id <> "-mode-attention"}
            type="button"
            role="tab"
            class={["inbox-pill inbox-pill-xs", @mode == "attention" && "is-active"]}
            aria-selected={to_string(@mode == "attention")}
            phx-click="wb_inbox_pane_param"
            phx-value-pane_id={@pane_id}
            phx-value-mode="attention"
          >
            Attention
          </button>
        </div>

        <button
          :if={@subsessions_count > 0 or @subsessions?}
          id={@subsessions_btn_id}
          type="button"
          aria-pressed={to_string(@subsessions?)}
          class={["inbox-pill inbox-pill-xs", @subsessions? && "is-active"]}
          phx-click="wb_inbox_pane_param"
          phx-value-pane_id={@pane_id}
          phx-value-subsessions={to_string(not @subsessions?)}
        >
          Subsessions <span class="inbox-pill-count mono">{@subsessions_count}</span>
        </button>
      </div>

      <div class="wb-inbox-body">
        <InboxComponents.workspace_tree
          id={@tree_id}
          groups={@groups}
          current_session_id={@session_id}
          inbox_filter={@effective_filter}
          compact={true}
          show_workspace_header={@scope == "all"}
          open_pane_event={@open_pane_event}
          empty_message={@empty_message}
        />
      </div>
    </div>
    """
  end

  defp project_sessions(catalog, session, sid, opts) do
    %{scope: scope, mode: mode, subsessions?: include_subsessions?} = opts
    workspace = resolve_root_workspace(catalog, session, sid)

    scoped_sessions =
      case scope do
        "folder" -> folder_scoped_sessions(catalog, session, sid, workspace)
        "all" -> catalog.sessions
      end

    subsessions_count = CatalogState.subsession_count(scoped_sessions)

    filtered =
      if scope == "folder" and mode == "all" do
        scoped_sessions
      else
        CatalogState.filter_sessions(scoped_sessions, mode, "",
          include_subsessions: include_subsessions?
        )
      end

    groups =
      CatalogState.group_by_workspace(filtered, include_subsessions: include_subsessions?)

    effective_filter = %InboxFilter{
      mode: mode,
      workspace: if(scope == "folder", do: workspace),
      subsessions: include_subsessions?
    }

    {groups, subsessions_count, effective_filter}
  end

  defp resolve_root_workspace(catalog, session, sid) do
    current = catalog.by_id[sid] || session

    current_root =
      if not is_nil(current) and CatalogState.subsession?(current) do
        case CatalogState.ancestor_root_id(current, catalog.by_id) do
          nil -> current
          root_id -> catalog.by_id[root_id] || current
        end
      else
        current
      end

    if current_root, do: {current_root.env_id, current_root.cwd}
  end

  defp folder_scoped_sessions(catalog, session, sid, workspace) do
    current = catalog.by_id[sid] || session

    current_root_id =
      if not is_nil(current) and CatalogState.subsession?(current) do
        CatalogState.ancestor_root_id(current, catalog.by_id)
      end

    visible_roots =
      Enum.filter(catalog.sessions, fn s ->
        CatalogState.root_session?(s) and workspace == {s.env_id, s.cwd} and
          (s.session_id == sid or
             (not is_nil(current_root_id) and s.session_id == current_root_id) or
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

    visible_roots ++ visible_subsessions
  end

  defp resolve_subsessions(params, %FolderNav{show_subsessions?: fallback?}) do
    case Map.fetch(params, "subsessions") do
      {:ok, val} when is_boolean(val) -> val
      {:ok, "true"} -> true
      {:ok, "false"} -> false
      _ -> fallback?
    end
  end

  defp normalize_scope(scope) when scope in @valid_scopes, do: scope
  defp normalize_scope(_), do: "folder"

  defp normalize_mode(mode) when mode in @valid_modes, do: mode
  defp normalize_mode(_), do: "all"

  defp empty_message("folder", "all"), do: "No sessions in this folder."
  defp empty_message("folder", _mode), do: "No matching sessions in this folder."
  defp empty_message("all", _mode), do: "No sessions match the current filter."

  defp dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end
end
