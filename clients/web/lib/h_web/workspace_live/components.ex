defmodule HWeb.WorkspaceLive.Components do
  @moduledoc """
  Stateless function components for `HWeb.WorkspaceLive` directory rows and scan
  status banners.
  """

  use HWeb, :html

  alias HWeb.WorkspaceLive.Browser

  attr :status, :atom, default: nil

  def scan_status(assigns) do
    assigns = assign(assigns, :label, Browser.scan_status_label(assigns.status))

    ~H"""
    <p :if={@label} id="workspace-scan-status" role="status" class="muted">
      {@label}
    </p>
    """
  end

  attr :dir, :map, required: true
  attr :selected?, :boolean, default: false

  def folder_row(assigns) do
    menu_id = "folder-actions-" <> Base.url_encode64(assigns.dir.path, padding: false)
    assigns = assign(assigns, :menu_id, menu_id)

    ~H"""
    <li class="dir-row">
      <button
        type="button"
        class="dir-select"
        phx-click="select_dir"
        phx-value-path={@dir.path}
        aria-pressed={to_string(@selected?)}
        title={@dir.path}
      >
        <span class="dir-name mono">{@dir.name}/</span>
        <span :for={marker <- @dir.markers} class="badge mono">{marker}</span>
        <span
          :if={@dir.active_session_count > 0}
          class="badge badge-active"
          title="Active sessions"
        >
          {@dir.active_session_count} active
        </span>
        <span
          :if={@dir.direct_session_count > 0 or @dir.subtree_session_count > 0}
          class="badge mono"
        >
          {@dir.direct_session_count} direct / {@dir.subtree_session_count} total
        </span>
      </button>
      <button
        type="button"
        class="bar-button dir-menu-button"
        popovertarget={@menu_id}
        aria-label={"Folder actions for #{@dir.name}"}
        title="Folder actions"
      >
        <.icon name={:ellipsis} />
      </button>
      <div
        id={@menu_id}
        class="app-menu row-actions-popover"
        popover
        aria-label={"Actions for #{@dir.name}"}
      >
        <button
          type="button"
          phx-click="browse_dir"
          phx-value-path={@dir.path}
          data-dismiss-menu
        >
          Open folder
        </button>
        <button
          type="button"
          phx-click="review_workspace"
          phx-value-cwd={@dir.path}
          data-dismiss-menu
        >
          Review files
        </button>
        <button
          type="button"
          phx-click="prepare_session"
          phx-value-cwd={@dir.path}
          aria-haspopup="dialog"
          aria-controls="workspace-new-session"
          data-dismiss-menu
        >
          New session
        </button>
      </div>
    </li>
    """
  end
end
