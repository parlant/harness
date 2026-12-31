defmodule HWeb.DynamicWorkbench do
  @moduledoc """
  Declarative 2D dynamic tiling, internal pane tabs, floating-window,
  drag-to-dock, mobile pane switcher, and layout preset components driven by
  `H.WorkspaceLayout`.

  Layout markup never owns subscriptions, routes, or session state; pane
  content is rendered through the caller's `:pane` slot so LiveView change
  tracking remains intact.
  """

  use HWeb, :html

  alias HWeb.Extensions

  @builtin_add_panes [
    {"wb-add-files-pane", "file_browser", "left", "0.24", :folder, "File browser"},
    {"wb-add-preview-pane", "file_preview", "right", nil, :file_text, "File preview"},
    {"wb-add-sidebar-pane", "sidebar", "right", "0.72", :panel_right, "Session details"},
    {"wb-add-conversations-pane", "conversations", "right", "0.72", :git_branch, "Conversations"},
    {"wb-add-inbox-pane", "inbox", "right", "0.72", :inbox, "Sessions (Inbox)"}
  ]

  @doc "Builds the exclusive browser-tab URL for a workbench pane."
  @spec pane_tab_url(String.t(), String.t(), String.t(), map()) :: String.t()
  def pane_tab_url(session_id, conversation_id, pane_id, pane \\ %{})
      when is_binary(session_id) and is_binary(conversation_id) and is_binary(pane_id) do
    base = ~p"/sessions/#{session_id}/conversations/#{conversation_id}/panes/#{pane_id}"
    query = pane_tab_query(pane)

    if map_size(query) == 0 do
      base
    else
      base <> "?" <> URI.encode_query(query)
    end
  end

  @doc "Returns the ordered list of open pane IDs (tiled leaves and tabs left-to-right, then floating)."
  @spec ordered_pane_ids(map()) :: [String.t()]
  def ordered_pane_ids(workspace) when is_map(workspace) do
    tiled = collect_tiled_ids(workspace["root"])

    floating =
      workspace
      |> Map.get("floating", [])
      |> Enum.map(& &1["pane_id"])

    Enum.uniq(tiled ++ floating)
  end

  @doc "Returns a human-friendly title for a pane map."
  @spec pane_title(map()) :: String.t()
  def pane_title(%{"title" => title}) when is_binary(title) and title != "", do: title
  def pane_title(%{"kind" => "chat"}), do: "Chat"
  def pane_title(%{"kind" => "sidebar"}), do: "Session details"
  def pane_title(%{"kind" => "conversations"}), do: "Conversations"
  def pane_title(%{"kind" => "inbox"}), do: "Sessions"
  def pane_title(%{"kind" => "file_browser"}), do: "Files"

  def pane_title(%{"kind" => "file_preview", "params" => %{"path" => path}})
      when is_binary(path) and path != "",
      do: Path.basename(path)

  def pane_title(%{"kind" => "file_preview"}), do: "Preview"
  def pane_title(%{"kind" => "artifact"}), do: "Artifact"
  def pane_title(%{"kind" => "extension"}), do: "Extension"
  def pane_title(%{"id" => id}) when is_binary(id), do: id
  def pane_title(_), do: "Pane"

  @doc "Returns the Lucide icon atom representing a pane kind."
  @spec pane_icon(String.t() | nil) :: atom()
  def pane_icon("chat"), do: :message_square
  def pane_icon("sidebar"), do: :panel_right
  def pane_icon("conversations"), do: :git_branch
  def pane_icon("inbox"), do: :inbox
  def pane_icon("file_browser"), do: :folder
  def pane_icon("file_preview"), do: :file_text
  def pane_icon("artifact"), do: :app_window
  def pane_icon("extension"), do: :puzzle
  def pane_icon(_), do: :layout_grid

  attr :id, :string, default: "session-workbench"
  attr :workspace, :map, required: true
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  slot :pane, required: true

  def workspace(assigns) do
    ws = assigns.workspace
    panes = ws["panes"] || %{}
    floating = ws["floating"] || []
    tiled_ids = collect_tiled_ids(ws["root"])
    ordered_ids = Enum.uniq(tiled_ids ++ Enum.map(floating, & &1["pane_id"]))
    multi_pane? = map_size(panes) > 1 or floating != []
    single_pane? = not multi_pane?

    assigns =
      assign(assigns,
        panes: panes,
        root: ws["root"],
        floating: floating,
        active_pane_id: ws["active_pane_id"],
        tiled_count: length(tiled_ids),
        ordered_ids: ordered_ids,
        multi_pane?: multi_pane?,
        single_pane?: single_pane?
      )

    ~H"""
    <div
      id={@id}
      phx-hook="WorkbenchHeaderProximity"
      class={["wb-root", @multi_pane? && "wb-multi-pane", @single_pane? && "wb-single-pane"]}
      data-multi-pane={to_string(@multi_pane?)}
      data-active-pane={@active_pane_id}
    >
      <.mobile_pane_switcher
        :if={@multi_pane?}
        panes={@panes}
        ordered_ids={@ordered_ids}
        active_pane_id={@active_pane_id}
        review_file={@review_file}
        close_review_path={@close_review_path}
      />

      <div class="wb-tiled-stage">
        <.split_node
          :if={@root}
          node={@root}
          panes={@panes}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          pane_slot={@pane}
        />
      </div>

      <div :if={@floating != []} class="wb-floating-layer" aria-label="Floating panes">
        <.floating_window
          :for={float_entry <- @floating}
          float_entry={float_entry}
          pane={@panes[float_entry["pane_id"]]}
          panes={@panes}
          active_pane_id={@active_pane_id}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          pane_slot={@pane}
        />
      </div>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :panes, :map, required: true
  attr :tiled_count, :integer, default: 1
  attr :active_pane_id, :string, default: nil
  attr :single_pane?, :boolean, default: false
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :pane_slot, :any, required: true

  def split_node(%{node: %{"type" => "split"} = node} = assigns) do
    direction = if node["direction"] == "col", do: "col", else: "row"
    ratio = node["ratio"] || 0.5
    orientation = if direction == "row", do: "vertical", else: "horizontal"

    assigns =
      assign(assigns,
        split_id: node["id"],
        direction: direction,
        ratio: ratio,
        orientation: orientation,
        first_node: node["first"],
        second_node: node["second"]
      )

    ~H"""
    <div
      id={"wb-split-box-" <> @split_id}
      class={["wb-split", "wb-split-" <> @direction]}
      style={"--split-ratio: #{@ratio};"}
      data-split-box={@split_id}
      data-direction={@direction}
    >
      <div class="wb-split-first">
        <.split_node
          node={@first_node}
          panes={@panes}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          pane_slot={@pane_slot}
        />
      </div>
      <div
        id={"wb-splitter-" <> @split_id}
        class={["wb-splitter", "wb-splitter-" <> @direction]}
        role="separator"
        aria-orientation={@orientation}
        aria-label="Resize split"
        aria-valuemin="15"
        aria-valuemax="85"
        aria-valuenow={round(@ratio * 100)}
        tabindex="0"
        phx-hook="WorkbenchSplitter"
        data-split-id={@split_id}
        data-direction={@direction}
        data-ratio={@ratio}
      >
      </div>
      <div class="wb-split-second">
        <.split_node
          node={@second_node}
          panes={@panes}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          pane_slot={@pane_slot}
        />
      </div>
    </div>
    """
  end

  def split_node(%{node: %{"type" => "pane", "pane_id" => pane_id} = leaf} = assigns) do
    pane = Map.get(assigns.panes, pane_id)

    raw_tabs =
      case leaf["tabs"] do
        list when is_list(list) and list != [] -> list
        _ -> [pane_id]
      end

    tabs = Enum.filter(raw_tabs, &Map.has_key?(assigns.panes, &1))
    tabs = if tabs == [] and not is_nil(pane), do: [pane_id], else: tabs

    assigns = assign(assigns, pane_id: pane_id, pane: pane, tabs: tabs)

    ~H"""
    <.pane_chrome
      :if={@pane}
      pane={@pane}
      panes={@panes}
      tabs={@tabs}
      tiled_count={@tiled_count}
      active?={@active_pane_id == @pane_id}
      single_pane?={@single_pane?}
      floating?={false}
      session_id={@session_id}
      conversation_id={@conversation_id}
      review_file={@review_file}
      close_review_path={@close_review_path}
      pane_slot={@pane_slot}
    />
    """
  end

  attr :pane, :map, required: true
  attr :panes, :map, default: %{}
  attr :tabs, :list, default: []
  attr :tiled_count, :integer, default: 1
  attr :active?, :boolean, default: false
  attr :single_pane?, :boolean, default: false
  attr :floating?, :boolean, default: false
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :pane_slot, :any, required: true

  def pane_chrome(assigns) do
    pane = assigns.pane
    pane_id = pane["id"]
    panes = if map_size(assigns.panes) == 0, do: %{pane_id => pane}, else: assigns.panes
    tabs = if assigns.tabs == [], do: [pane_id], else: assigns.tabs
    multi_tab? = length(tabs) > 1
    title = pane_title(pane)
    can_float? = not assigns.floating? and assigns.tiled_count > 1
    can_close? = pane["closable"] != false
    show_header? = not assigns.single_pane? or multi_tab?

    active_review_close_patch? =
      review_close_patch?(pane, assigns.review_file, assigns.close_review_path)

    tab_items =
      Enum.flat_map(tabs, fn tab_id ->
        case Map.get(panes, tab_id) do
          %{} = tab_pane ->
            [
              %{
                id: tab_id,
                title: pane_title(tab_pane),
                icon: pane_icon(tab_pane["kind"]),
                active?: tab_id == pane_id,
                closable?: tab_pane["closable"] != false,
                review_close_patch?:
                  review_close_patch?(tab_pane, assigns.review_file, assigns.close_review_path)
              }
            ]

          _ ->
            []
        end
      end)

    assigns =
      assign(assigns,
        pane_id: pane_id,
        title: title,
        tabs: tabs,
        tab_items: tab_items,
        tab_count: length(tab_items),
        multi_tab?: multi_tab?,
        can_float?: can_float?,
        can_close?: can_close?,
        show_header?: show_header?,
        active_review_close_patch?: active_review_close_patch?,
        tab_url: pane_tab_url(assigns.session_id, assigns.conversation_id, pane_id, pane)
      )

    ~H"""
    <section
      id={"wb-pane-" <> dom_safe_id(@pane_id)}
      class={[
        "wb-pane",
        @active? && "is-active",
        @single_pane? && "is-single-pane",
        @floating? && "is-floating-body"
      ]}
      data-pane-id={@pane_id}
      data-pane-kind={@pane["kind"]}
      data-tab-count={@tab_count}
      data-active={to_string(@active?)}
      data-single-pane={to_string(@single_pane?)}
      phx-hook={if(not @floating?, do: "WorkbenchPaneDock")}
      aria-label={@title}
    >
      <header :if={@show_header?} class="wb-pane-header">
        <div
          class={["wb-pane-tabs", @floating? && "wb-float-drag-handle"]}
          role="tablist"
          aria-label="Pane tabs"
        >
          <div
            :for={tab <- @tab_items}
            class={["wb-tab", tab.active? && "is-active", not @floating? && "wb-pane-drag-handle"]}
            draggable={if(not @floating?, do: "true")}
            data-drag-pane-id={tab.id}
            data-tab-pane-id={tab.id}
          >
            <button
              type="button"
              role="tab"
              class="wb-tab-btn"
              aria-selected={to_string(tab.active?)}
              phx-click="wb_activate_tab"
              phx-value-pane_id={tab.id}
              title={tab.title}
            >
              <.icon name={tab.icon} class="wb-pane-icon icon-xs muted" />
              <span class="wb-tab-title">{tab.title}</span>
            </button>
            <.link
              :if={@multi_tab? and tab.closable? and tab.review_close_patch?}
              id="close-session-file-review"
              patch={@close_review_path}
              replace
              class="wb-tab-close"
              aria-label={"Close " <> tab.title}
              title="Close tab"
            >
              <.icon name={:x} class="icon-xs" />
            </.link>
            <button
              :if={@multi_tab? and tab.closable? and not tab.review_close_patch?}
              type="button"
              class="wb-tab-close"
              phx-click="wb_close_pane"
              phx-value-pane_id={tab.id}
              aria-label={"Close " <> tab.title}
              title="Close tab"
            >
              <.icon name={:x} class="icon-xs" />
            </button>
          </div>
        </div>

        <div class="wb-pane-actions">
          <button
            :if={@can_float?}
            type="button"
            class="bar-button wb-pane-action"
            phx-click="wb_float_pane"
            phx-value-pane_id={@pane_id}
            aria-label={"Float " <> @title}
            title="Pop out as floating window"
          >
            <.icon name={:picture_in_picture_2} class="icon-xs" />
          </button>

          <button
            :if={@floating?}
            type="button"
            class="bar-button wb-pane-action"
            phx-click="wb_dock_pane"
            phx-value-pane_id={@pane_id}
            aria-label={"Dock " <> @title}
            title="Dock into workspace"
          >
            <.icon name={:columns_2} class="icon-xs" />
          </button>

          <.link
            href={@tab_url}
            target="_blank"
            rel="noopener"
            class="bar-button wb-pane-action"
            title="Open pane in new browser tab"
            aria-label={"Open " <> @title <> " in new tab"}
          >
            <.icon name={:external_link} class="icon-xs" />
          </.link>

          <.link
            :if={not @multi_tab? and @can_close? and @active_review_close_patch?}
            id="close-session-file-review"
            patch={@close_review_path}
            replace
            class="bar-button wb-pane-action"
            aria-label={"Close " <> @title}
            title="Close pane"
          >
            <.icon name={:x} class="icon-xs" />
          </.link>

          <button
            :if={not @multi_tab? and @can_close? and not @active_review_close_patch?}
            type="button"
            class="bar-button wb-pane-action"
            phx-click="wb_close_pane"
            phx-value-pane_id={@pane_id}
            aria-label={"Close " <> @title}
            title="Close pane"
          >
            <.icon name={:x} class="icon-xs" />
          </button>
        </div>
      </header>

      <div class="wb-pane-body">
        {render_slot(@pane_slot, @pane)}
      </div>

      <div :if={not @floating?} class="wb-drop-zones" aria-hidden="true">
        <div class="wb-drop-indicator wb-drop-tab">Add tab</div>
        <div class="wb-drop-indicator wb-drop-left">Dock left</div>
        <div class="wb-drop-indicator wb-drop-right">Dock right</div>
        <div class="wb-drop-indicator wb-drop-top">Dock top</div>
        <div class="wb-drop-indicator wb-drop-bottom">Dock bottom</div>
        <div class="wb-drop-indicator wb-drop-center">Add tab</div>
      </div>
    </section>
    """
  end

  attr :float_entry, :map, required: true
  attr :pane, :map, default: nil
  attr :panes, :map, default: %{}
  attr :active_pane_id, :string, default: nil
  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :pane_slot, :any, required: true

  def floating_window(assigns) do
    f = assigns.float_entry
    pane = assigns.pane
    pane_id = f["pane_id"]
    title = pane_title(pane)

    assigns =
      assign(assigns,
        pane_id: pane_id,
        title: title,
        active?: assigns.active_pane_id == pane_id,
        x: f["x"] || 80,
        y: f["y"] || 80,
        w: f["w"] || 640,
        h: f["h"] || 480,
        z: 100 + (f["z"] || 1)
      )

    ~H"""
    <section
      :if={@pane}
      id={"wb-float-" <> dom_safe_id(@pane_id)}
      class={["wb-floating-window", @active? && "is-active"]}
      role="dialog"
      aria-label={@title}
      style={"left:#{@x}px;top:#{@y}px;width:#{@w}px;height:#{@h}px;z-index:#{@z};"}
      phx-hook="WorkbenchFloating"
      data-pane-id={@pane_id}
      data-active={to_string(@active?)}
      data-x={@x}
      data-y={@y}
      data-w={@w}
      data-h={@h}
    >
      <.pane_chrome
        pane={@pane}
        panes={@panes}
        tabs={[@pane_id]}
        active?={@active?}
        single_pane?={false}
        floating?={true}
        session_id={@session_id}
        conversation_id={@conversation_id}
        review_file={@review_file}
        close_review_path={@close_review_path}
        pane_slot={@pane_slot}
      />
      <div class="wb-resize-handle wb-resize-e" data-resize="e" aria-hidden="true"></div>
      <div class="wb-resize-handle wb-resize-s" data-resize="s" aria-hidden="true"></div>
      <div class="wb-resize-handle wb-resize-se" data-resize="se" aria-hidden="true"></div>
    </section>
    """
  end

  attr :panes, :map, required: true
  attr :ordered_ids, :list, required: true
  attr :active_pane_id, :string, default: nil
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil

  def mobile_pane_switcher(assigns) do
    items =
      Enum.flat_map(assigns.ordered_ids, fn pane_id ->
        case Map.get(assigns.panes, pane_id) do
          %{} = pane ->
            [
              %{
                id: pane_id,
                title: pane_title(pane),
                icon: pane_icon(pane["kind"]),
                active?: assigns.active_pane_id == pane_id,
                closable?: pane["closable"] != false,
                review_close_patch?:
                  review_close_patch?(pane, assigns.review_file, assigns.close_review_path)
              }
            ]

          _ ->
            []
        end
      end)

    assigns = assign(assigns, :items, items)

    ~H"""
    <nav class="wb-mobile-tabs" role="tablist" aria-label="Open workspace panes">
      <div
        :for={item <- @items}
        class={["wb-mobile-tab", item.active? && "is-active"]}
      >
        <button
          type="button"
          role="tab"
          class="wb-mobile-tab-btn"
          aria-selected={to_string(item.active?)}
          phx-click="wb_focus_pane"
          phx-value-pane_id={item.id}
        >
          <.icon name={item.icon} class="icon-xs" />
          <span>{item.title}</span>
        </button>
        <.link
          :if={item.active? and item.closable? and item.review_close_patch?}
          patch={@close_review_path}
          replace
          class="wb-mobile-tab-close"
          aria-label={"Close " <> item.title}
          title={"Close " <> item.title}
        >
          <.icon name={:x} class="icon-xs" />
        </.link>
        <button
          :if={item.active? and item.closable? and not item.review_close_patch?}
          type="button"
          class="wb-mobile-tab-close"
          phx-click="wb_close_pane"
          phx-value-pane_id={item.id}
          aria-label={"Close " <> item.title}
          title={"Close " <> item.title}
        >
          <.icon name={:x} class="icon-xs" />
        </button>
      </div>
    </nav>
    """
  end

  attr :session_id, :string, required: true
  attr :conversation_id, :string, required: true
  attr :workspace, :map, required: true
  attr :workspace_presets, :map, required: true
  attr :extension_panes, :list, default: nil

  def layout_menu(assigns) do
    ext_panes = assigns.extension_panes || Extensions.panes()
    presets = Map.get(assigns.workspace_presets, :presets, [])
    default_preset_id = Map.get(assigns.workspace_presets, :default_preset_id, "default")
    active_preset_id = Map.get(assigns.workspace, "preset_id")

    assigns =
      assign(assigns,
        builtin_add_panes: @builtin_add_panes,
        ext_panes: ext_panes,
        presets: presets,
        default_preset_id: default_preset_id,
        active_preset_id: active_preset_id,
        chat_tab_url: pane_tab_url(assigns.session_id, assigns.conversation_id, "chat", %{})
      )

    ~H"""
    <div
      id="session-layout-menu"
      class="app-menu wb-layout-menu"
      popover
      aria-label="Workspace layout"
    >
      <div class="wb-menu-section">
        <div class="wb-menu-section-label">Add pane</div>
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
          <.icon name={icon} class="icon-xs" />
          <span>{label}</span>
        </button>
        <button
          :for={ext_pane <- @ext_panes}
          id={"wb-add-ext-" <> dom_safe_id(ext_pane.ext_id <> "-" <> ext_pane.id)}
          type="button"
          phx-click="wb_open_pane"
          phx-value-kind="extension"
          phx-value-ext_id={ext_pane.ext_id}
          phx-value-pane_slug={ext_pane.id}
          phx-value-title={ext_pane.title}
          data-dismiss-menu
        >
          <.icon name={:puzzle} class="icon-xs" />
          <span>{ext_pane.title}</span>
        </button>
        <.link
          id="wb-open-chat-tab"
          href={@chat_tab_url}
          target="_blank"
          rel="noopener"
        >
          <.icon name={:external_link} class="icon-xs" />
          <span>Open chat in new tab</span>
        </.link>
      </div>

      <div class="wb-menu-section wb-menu-divider">
        <div class="wb-menu-section-label">Presets</div>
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
            <.icon name={:star} class="icon-xs" />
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
            <.icon name={:trash_2} class="icon-xs" />
          </button>
        </div>
      </div>

      <div class="wb-menu-section wb-menu-divider">
        <div class="wb-menu-section-label">Save current layout</div>
        <form id="wb-save-preset-form" class="wb-save-preset-form" phx-submit="wb_save_preset">
          <input
            id="wb-save-preset-name"
            type="text"
            name="name"
            class="input input-sm"
            placeholder="Preset name…"
            maxlength="80"
            required
          />
          <label class="wb-save-preset-default">
            <input type="checkbox" name="set_default" value="true" />
            <span>Set as default for new sessions</span>
          </label>
          <button type="submit" class="btn btn-sm btn-primary">Save preset</button>
        </form>
      </div>

      <div class="wb-menu-section wb-menu-divider">
        <button
          id="wb-reset-layout"
          type="button"
          phx-click="wb_reset_layout"
          data-dismiss-menu
        >
          <.icon name={:rotate_ccw} class="icon-xs" />
          <span>Reset layout</span>
        </button>
      </div>
    </div>
    """
  end

  defp review_close_patch?(pane, review_file, close_review_path) do
    pane["kind"] == "file_preview" and is_binary(review_file) and
      get_in(pane, ["params", "path"]) == review_file and is_binary(close_review_path)
  end

  defp collect_tiled_ids(nil), do: []

  defp collect_tiled_ids(%{"type" => "pane", "tabs" => tabs})
       when is_list(tabs) and tabs != [],
       do: tabs

  defp collect_tiled_ids(%{"type" => "pane", "pane_id" => id}), do: [id]

  defp collect_tiled_ids(%{"type" => "split", "first" => first, "second" => second}) do
    collect_tiled_ids(first) ++ collect_tiled_ids(second)
  end

  defp collect_tiled_ids(_), do: []

  defp pane_tab_query(%{"kind" => "file_preview", "params" => params}) when is_map(params) do
    %{}
    |> maybe_put_query("path", params["path"])
    |> maybe_put_query("source", params["source"])
  end

  defp pane_tab_query(%{"kind" => "file_browser", "params" => params}) when is_map(params) do
    %{}
    |> maybe_put_query("tab", params["tab"])
    |> maybe_put_query("commit", params["commit"])
  end

  defp pane_tab_query(%{"kind" => "inbox", "params" => params}) when is_map(params) do
    subsessions =
      case Map.fetch(params, "subsessions") do
        {:ok, true} -> "true"
        {:ok, false} -> "false"
        _ -> nil
      end

    %{}
    |> maybe_put_query("scope", params["scope"])
    |> maybe_put_query("mode", params["mode"])
    |> maybe_put_query("subsessions", subsessions)
  end

  defp pane_tab_query(_), do: %{}

  defp maybe_put_query(map, _key, val) when not is_binary(val) or val == "", do: map
  defp maybe_put_query(map, key, val), do: Map.put(map, key, val)

  defp dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end
end
