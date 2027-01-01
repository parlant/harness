defmodule HWeb.DynamicWorkbench.Menu do
  @moduledoc """
  Unified workbench pane-launcher and preset sections rendered inside the
  top-left `#app-menu` popover on `HWeb.SessionLive`.
  """

  use HWeb, :html

  alias HWeb.{DynamicWorkbench, Extensions}

  @builtin_add_panes [
    {"wb-add-workspaces-pane", "workspaces", "left", "0.30", :folders, "Workspaces"},
    {"wb-add-inbox-pane", "inbox", "right", "0.72", :inbox, "Sessions"},
    {"wb-add-files-pane", "file_browser", "left", "0.24", :folder, "File browser"},
    {"wb-add-preview-pane", "file_preview", "right", nil, :file_text, "File preview"},
    {"wb-add-sidebar-pane", "sidebar", "right", "0.72", :panel_right, "Session details"},
    {"wb-add-conversations-pane", "conversations", "right", "0.72", :git_branch, "Conversations"},
    {"wb-add-settings-pane", "settings", "tab", nil, :settings, "Settings"}
  ]

  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :workspace, :map, required: true
  attr :workspace_presets, :map, required: true
  attr :extension_panes, :list, default: nil

  def workbench_sections(assigns) do
    ext_panes = assigns.extension_panes || Extensions.panes()
    presets = Map.get(assigns.workspace_presets, :presets, [])
    default_preset_id = Map.get(assigns.workspace_presets, :default_preset_id, "default")
    active_preset_id = Map.get(assigns.workspace, "preset_id")
    active_pane_id = Map.get(assigns.workspace, "active_pane_id")

    active_pane =
      if is_binary(active_pane_id), do: get_in(assigns.workspace, ["panes", active_pane_id])

    active_pane_tab_url =
      if is_binary(active_pane_id) and is_map(active_pane) do
        DynamicWorkbench.pane_tab_url(
          assigns.session_id,
          assigns.conversation_id,
          active_pane_id,
          active_pane
        )
      end

    assigns =
      assign(assigns,
        builtin_add_panes: @builtin_add_panes,
        ext_panes: ext_panes,
        presets: presets,
        default_preset_id: default_preset_id,
        active_preset_id: active_preset_id,
        active_pane_tab_url: active_pane_tab_url
      )

    ~H"""
    <div class="wb-menu-section wb-menu-divider">
      <div class="wb-menu-section-label">Open pane</div>
      <button
        :for={{id, kind, position, ratio, icon, label} <- @builtin_add_panes}
        id={id}
        type="button"
        phx-click="wb_open_pane"
        phx-value-kind={kind}
        phx-value-position={position}
        phx-value-ratio={ratio}
        data-dismiss-menu
      >
        <.icon name={icon} class="icon-xs app-menu-icon" />
        <span>{label}</span>
      </button>
      <button
        :for={ext_pane <- @ext_panes}
        id={"wb-add-ext-" <> DynamicWorkbench.dom_safe_id(ext_pane.ext_id <> "-" <> ext_pane.id)}
        type="button"
        phx-click="wb_open_pane"
        phx-value-kind="extension"
        phx-value-ext_id={ext_pane.ext_id}
        phx-value-pane_slug={ext_pane.id}
        phx-value-title={ext_pane.title}
        phx-value-position={if(ext_pane.kind == :page, do: "tab", else: "right")}
        data-dismiss-menu
      >
        <.icon name={ext_pane_icon(ext_pane)} class="icon-xs app-menu-icon" />
        <span>{ext_pane.title}</span>
      </button>
    </div>

    <details
      id="wb-presets-disclosure"
      class="wb-menu-section wb-menu-divider wb-presets-disclosure"
      open
      phx-hook="WorkbenchPresetsDisclosure"
      phx-mounted={JS.ignore_attributes(["open"])}
    >
      <summary id="wb-presets-summary" class="wb-menu-section-label wb-menu-section-summary">
        <span>Layout presets</span>
        <.icon name={:chevron_right} class="icon-xs wb-menu-summary-chevron" />
      </summary>

      <div class="wb-presets-disclosure-body">
        <div :for={preset <- @presets} class="wb-preset-row">
          <button
            id={"wb-preset-" <> preset["id"]}
            type="button"
            class={["wb-preset-apply", @active_preset_id == preset["id"] && "is-active"]}
            phx-click="wb_apply_preset"
            phx-value-preset_id={preset["id"]}
            data-dismiss-menu
          >
            <span>{preset["name"]}</span>
            <span :if={@default_preset_id == preset["id"]} class="badge badge-xs">default</span>
          </button>
          <button
            id={"wb-preset-default-" <> preset["id"]}
            type="button"
            class={["wb-preset-icon-btn", @default_preset_id == preset["id"] && "is-default"]}
            phx-click="wb_set_default_preset"
            phx-value-preset_id={preset["id"]}
            aria-pressed={to_string(@default_preset_id == preset["id"])}
            aria-label={"Set #{preset["name"]} as default preset"}
            title="Set as default for new sessions"
          >
            <.icon name={:star} class="icon-xs app-menu-icon" />
          </button>
          <button
            :if={preset["builtin"] != true}
            id={"wb-preset-delete-" <> preset["id"]}
            type="button"
            class="wb-preset-icon-btn wb-preset-delete"
            phx-click="wb_delete_preset"
            phx-value-preset_id={preset["id"]}
            aria-label={"Delete preset #{preset["name"]}"}
            title="Delete preset"
          >
            <.icon name={:trash_2} class="icon-xs app-menu-icon" />
          </button>
        </div>

        <form id="wb-save-preset-form" class="wb-save-preset-form" phx-submit="wb_save_preset">
          <input
            id="wb-save-preset-name"
            type="text"
            name="name"
            class="input input-sm"
            placeholder="Save layout as preset…"
            maxlength="80"
            required
          />
          <label class="wb-save-preset-default">
            <input type="checkbox" name="set_default" value="true" />
            <span>Set as default for new sessions</span>
          </label>
          <button type="submit" class="btn btn-sm btn-primary">Save preset</button>
        </form>

        <button
          id="wb-reset-layout"
          type="button"
          phx-click="wb_reset_layout"
          data-dismiss-menu
        >
          <.icon name={:rotate_ccw} class="icon-xs app-menu-icon" />
          <span>Reset layout</span>
        </button>
        <.link
          :if={@active_pane_tab_url}
          id="wb-open-chat-tab"
          href={@active_pane_tab_url}
          target="_blank"
          rel="noopener"
        >
          <.icon name={:external_link} class="icon-xs app-menu-icon" />
          <span>Open active pane in new tab</span>
        </.link>
      </div>
    </details>
    """
  end

  defp ext_pane_icon(%{id: "analytics"}), do: :bar_chart_3
  defp ext_pane_icon(_), do: :puzzle
end
