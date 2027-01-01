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

  alias HWeb.{CatalogState, DynamicWorkbench, InboxComponents, InboxFilter}
  alias HWeb.SessionLive.FolderNav

  @valid_scopes ~w(folder all)
  @valid_modes ~w(all inbox attention running archived)

  attr :pane, :map, required: true
  attr :catalog, :map, required: true
  attr :session, :map, default: nil
  attr :session_id, :string, default: nil
  attr :folder_nav, FolderNav, required: true
  attr :cwd_missing?, :boolean, default: false
  attr :open_pane_event, :string, default: nil

  def inbox_pane(assigns) do
    pane = assigns.pane
    pane_id = pane["id"] || "inbox"
    primary? = pane_id == "inbox"
    dom_id = DynamicWorkbench.dom_safe_id(pane_id)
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
        empty_message: empty_message(scope, mode, assigns.session_id)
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
    {workspace, folder_sessions} = FolderNav.scoped_sessions(catalog, session, sid)

    scoped_sessions =
      case scope do
        "folder" -> folder_sessions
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

  defp empty_message("folder", _mode, nil),
    do: "No active session selected — switch to All folders or open a session."

  defp empty_message("folder", "all", _sid), do: "No sessions in this folder."
  defp empty_message("folder", _mode, _sid), do: "No matching sessions in this folder."
  defp empty_message("all", _mode, _sid), do: "No sessions match the current filter."
end
