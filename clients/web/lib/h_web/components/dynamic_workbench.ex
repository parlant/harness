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

  @doc "Sanitizes a pane or extension identifier into a safe HTML DOM ID fragment."
  @spec dom_safe_id(String.t()) :: String.t()
  def dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end

  @doc "Builds the exclusive browser-tab URL for a workbench pane."
  @spec pane_tab_url(String.t() | nil, String.t() | nil, String.t(), map()) :: String.t() | nil
  def pane_tab_url(session_id, conversation_id, pane_id, pane \\ %{})

  def pane_tab_url(session_id, conversation_id, pane_id, pane) when is_binary(pane_id) do
    {target_sid, target_cid, target_pane_id} =
      resolve_tab_target(session_id, conversation_id, pane_id, pane)

    base =
      cond do
        is_binary(target_sid) and target_sid != "" ->
          ~p"/sessions/#{target_sid}/conversations/#{target_cid || "1"}/panes/#{target_pane_id}"

        pane["kind"] == "chat" ->
          nil

        true ->
          ~p"/panes/#{target_pane_id}"
      end

    if is_nil(base) do
      nil
    else
      query = pane_tab_query(pane)
      if map_size(query) == 0, do: base, else: base <> "?" <> URI.encode_query(query)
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
  def pane_title(%{"kind" => "workspaces"}), do: "Workspaces"
  def pane_title(%{"kind" => "file_browser"}), do: "Files"

  def pane_title(%{"kind" => "file_preview", "params" => %{"path" => path}})
      when is_binary(path) and path != "",
      do: Path.basename(path)

  def pane_title(%{"kind" => "file_preview"}), do: "Preview"
  def pane_title(%{"kind" => "artifact"}), do: "Artifact"
  def pane_title(%{"kind" => "extension"}), do: "Extension"
  def pane_title(%{"kind" => "settings"}), do: "Settings"
  def pane_title(%{"kind" => "agent_settings"}), do: "Agent settings"
  def pane_title(%{"kind" => "tool_inspection"}), do: "Tool call"
  def pane_title(%{"kind" => "session_tree"}), do: "Session tree"
  def pane_title(%{"kind" => "slash_help"}), do: "Slash commands"
  def pane_title(%{"id" => id}) when is_binary(id), do: id
  def pane_title(_), do: "Pane"

  @doc "Returns the Lucide icon atom representing a pane kind."
  @spec pane_icon(String.t() | nil) :: atom()
  def pane_icon("chat"), do: :message_square
  def pane_icon("sidebar"), do: :panel_right
  def pane_icon("conversations"), do: :git_branch
  def pane_icon("inbox"), do: :inbox
  def pane_icon("workspaces"), do: :folders
  def pane_icon("file_browser"), do: :folder
  def pane_icon("file_preview"), do: :file_text
  def pane_icon("artifact"), do: :app_window
  def pane_icon("extension"), do: :puzzle
  def pane_icon("settings"), do: :settings
  def pane_icon("agent_settings"), do: :sliders_horizontal
  def pane_icon("tool_inspection"), do: :terminal
  def pane_icon("session_tree"), do: :network
  def pane_icon("slash_help"), do: :circle_help
  def pane_icon(_), do: :layout_grid

  attr :id, :string, default: "session-workbench"
  attr :workbench_id, :string, default: "default"
  attr :workspace, :map, required: true
  attr :pane_titles, :map, default: %{}
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :from_inbox?, :boolean, default: false
  attr :inbox_filter, :any, default: nil
  attr :socket, :any, default: nil
  slot :pane, required: true

  def workspace(assigns) do
    ws = assigns.workspace
    panes = ws["panes"] || %{}
    floating = ws["floating"] || []
    tiled_ids = collect_tiled_ids(ws["root"])
    ordered_ids = Enum.uniq(tiled_ids ++ Enum.map(floating, & &1["pane_id"]))
    empty_stage? = map_size(panes) == 0 and floating == []
    multi_pane? = map_size(panes) > 1 or floating != []
    single_pane? = not multi_pane? and not empty_stage?

    root_has_non_chat? = Enum.any?(tiled_ids, &(get_in(panes, [&1, "kind"]) != "chat"))

    assigns =
      assign(assigns,
        panes: panes,
        root: ws["root"],
        root_slot: if(root_has_non_chat?, do: assigns.pane),
        floating: floating,
        active_pane_id: ws["active_pane_id"],
        tiled_count: length(tiled_ids),
        ordered_ids: ordered_ids,
        empty_stage?: empty_stage?,
        multi_pane?: multi_pane?,
        single_pane?: single_pane?
      )

    ~H"""
    <div
      id={@id}
      phx-hook="WorkbenchHeaderProximity"
      class={["wb-root", @multi_pane? && "wb-multi-pane", @single_pane? && "wb-single-pane"]}
      data-workbench-id={@workbench_id}
      data-pane-count={map_size(@panes)}
      data-multi-pane={to_string(@multi_pane?)}
      data-active-pane={@active_pane_id}
      data-active-session-id={@session_id}
      data-active-conversation-id={if(@session_id, do: @conversation_id)}
    >
      <.mobile_pane_switcher
        :if={@multi_pane?}
        panes={@panes}
        pane_titles={@pane_titles}
        ordered_ids={@ordered_ids}
        active_pane_id={@active_pane_id}
        review_file={@review_file}
        close_review_path={@close_review_path}
      />

      <div class="wb-tiled-stage">
        <div :if={@empty_stage?} id="wb-empty-stage" class="wb-pane-empty">
          <p class="muted">No panes are currently open in this workbench.</p>
          <div class="wb-empty-actions">
            <button
              id="wb-empty-open-workspaces"
              type="button"
              class="btn btn-sm btn-primary"
              phx-click="wb_open_pane"
              phx-value-kind="workspaces"
            >
              Open Workspaces
            </button>
            <button
              id="wb-empty-open-inbox"
              type="button"
              class="btn btn-sm"
              phx-click="wb_open_pane"
              phx-value-kind="inbox"
              phx-value-scope="all"
            >
              Open Sessions
            </button>
          </div>
        </div>

        <.split_node
          :if={@root}
          node={@root}
          panes={@panes}
          pane_titles={@pane_titles}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
          socket={@socket}
          pane_slot={@root_slot}
        />
      </div>

      <div :if={@floating != []} class="wb-floating-layer" aria-label="Floating panes">
        <.floating_window
          :for={float_entry <- @floating}
          float_entry={float_entry}
          pane={@panes[float_entry["pane_id"]]}
          panes={@panes}
          pane_titles={@pane_titles}
          active_pane_id={@active_pane_id}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
          socket={@socket}
          pane_slot={if(get_in(@panes, [float_entry["pane_id"], "kind"]) != "chat", do: @pane)}
        />
      </div>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :panes, :map, required: true
  attr :pane_titles, :map, default: %{}
  attr :tiled_count, :integer, default: 1
  attr :active_pane_id, :string, default: nil
  attr :single_pane?, :boolean, default: false
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :from_inbox?, :boolean, default: false
  attr :inbox_filter, :any, default: nil
  attr :socket, :any, default: nil
  attr :pane_slot, :any, default: nil

  def split_node(%{node: %{"type" => "split"} = node} = assigns) do
    direction = if node["direction"] == "col", do: "col", else: "row"
    ratio = node["ratio"] || 0.5
    orientation = if direction == "row", do: "vertical", else: "horizontal"

    first_ids = collect_tiled_ids(node["first"])
    second_ids = collect_tiled_ids(node["second"])
    first_has_non_chat? = Enum.any?(first_ids, &(get_in(assigns.panes, [&1, "kind"]) != "chat"))
    second_has_non_chat? = Enum.any?(second_ids, &(get_in(assigns.panes, [&1, "kind"]) != "chat"))

    assigns =
      assign(assigns,
        split_id: node["id"],
        direction: direction,
        ratio: ratio,
        orientation: orientation,
        first_node: node["first"],
        second_node: node["second"],
        first_panes: Map.take(assigns.panes, first_ids),
        first_titles: Map.take(assigns.pane_titles, first_ids),
        first_slot: if(first_has_non_chat?, do: assigns.pane_slot),
        second_panes: Map.take(assigns.panes, second_ids),
        second_titles: Map.take(assigns.pane_titles, second_ids),
        second_slot: if(second_has_non_chat?, do: assigns.pane_slot)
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
          panes={@first_panes}
          pane_titles={@first_titles}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
          socket={@socket}
          pane_slot={@first_slot}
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
          panes={@second_panes}
          pane_titles={@second_titles}
          tiled_count={@tiled_count}
          active_pane_id={@active_pane_id}
          single_pane?={@single_pane?}
          session_id={@session_id}
          conversation_id={@conversation_id}
          review_file={@review_file}
          close_review_path={@close_review_path}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
          socket={@socket}
          pane_slot={@second_slot}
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
    tab_panes = Map.take(assigns.panes, tabs)
    tab_titles = Map.take(assigns.pane_titles, tabs)

    assigns =
      assign(assigns,
        pane_id: pane_id,
        pane: pane,
        tabs: tabs,
        tab_panes: tab_panes,
        tab_titles: tab_titles
      )

    ~H"""
    <.pane_chrome
      :if={@pane}
      pane={@pane}
      panes={@tab_panes}
      pane_titles={@tab_titles}
      tabs={@tabs}
      tiled_count={@tiled_count}
      active?={@active_pane_id == @pane_id}
      single_pane?={@single_pane?}
      floating?={false}
      session_id={@session_id}
      conversation_id={@conversation_id}
      review_file={@review_file}
      close_review_path={@close_review_path}
      from_inbox?={@from_inbox?}
      inbox_filter={@inbox_filter}
      socket={@socket}
      pane_slot={if(@pane["kind"] != "chat", do: @pane_slot)}
    />
    """
  end

  attr :pane, :map, required: true
  attr :panes, :map, default: %{}
  attr :pane_titles, :map, default: %{}
  attr :tabs, :list, default: []
  attr :tiled_count, :integer, default: 1
  attr :active?, :boolean, default: false
  attr :single_pane?, :boolean, default: false
  attr :floating?, :boolean, default: false
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :from_inbox?, :boolean, default: false
  attr :inbox_filter, :any, default: nil
  attr :socket, :any, default: nil
  attr :pane_slot, :any, default: nil

  def pane_chrome(assigns) do
    pane = assigns.pane
    pane_id = pane["id"]
    panes = if map_size(assigns.panes) == 0, do: %{pane_id => pane}, else: assigns.panes
    tabs = if assigns.tabs == [], do: [pane_id], else: assigns.tabs
    multi_tab? = length(tabs) > 1
    title = resolve_pane_title(pane, assigns.pane_titles)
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
                title: resolve_pane_title(tab_pane, assigns.pane_titles),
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

    tab_chat_panes =
      Enum.flat_map(tabs, fn tab_id ->
        case Map.get(panes, tab_id) do
          %{"kind" => "chat"} = tab_pane -> [tab_pane]
          _ -> []
        end
      end)

    is_chat_active? = pane["kind"] == "chat"

    assigns =
      assign(assigns,
        pane_id: pane_id,
        is_chat_active?: is_chat_active?,
        title: title,
        tabs: tabs,
        tab_items: tab_items,
        tab_count: length(tab_items),
        multi_tab?: multi_tab?,
        can_float?: can_float?,
        can_close?: can_close?,
        show_header?: show_header?,
        active_review_close_patch?: active_review_close_patch?,
        tab_url: pane_tab_url(assigns.session_id, assigns.conversation_id, pane_id, pane),
        tab_chat_panes: tab_chat_panes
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
            :if={@tab_url}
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

      <%= if @is_chat_active? do %>
        <.chat_tab_host
          tab_chat_panes={@tab_chat_panes}
          active_tab_id={@pane_id}
          socket={@socket}
          session_id={@session_id}
          conversation_id={@conversation_id}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
        />
      <% else %>
        <div class="wb-pane-body">
          {render_slot(@pane_slot, @pane)}
          <.chat_tab_host
            :if={@tab_chat_panes != []}
            tab_chat_panes={@tab_chat_panes}
            active_tab_id=""
            socket={@socket}
            session_id={@session_id}
            conversation_id={@conversation_id}
            from_inbox?={@from_inbox?}
            inbox_filter={@inbox_filter}
            hidden_all?={true}
          />
        </div>
      <% end %>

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
  attr :pane_titles, :map, default: %{}
  attr :active_pane_id, :string, default: nil
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :review_file, :string, default: nil
  attr :close_review_path, :string, default: nil
  attr :from_inbox?, :boolean, default: false
  attr :inbox_filter, :any, default: nil
  attr :socket, :any, default: nil
  attr :pane_slot, :any, default: nil

  def floating_window(assigns) do
    f = assigns.float_entry
    pane = assigns.pane
    pane_id = f["pane_id"]
    title = resolve_pane_title(pane, assigns.pane_titles)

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
        panes={%{@pane_id => @pane}}
        pane_titles={Map.take(@pane_titles, [@pane_id])}
        tabs={[@pane_id]}
        active?={@active?}
        single_pane?={false}
        floating?={true}
        session_id={@session_id}
        conversation_id={@conversation_id}
        review_file={@review_file}
        close_review_path={@close_review_path}
        from_inbox?={@from_inbox?}
        inbox_filter={@inbox_filter}
        socket={@socket}
        pane_slot={if(@pane["kind"] != "chat", do: @pane_slot)}
      />
      <div class="wb-resize-handle wb-resize-e" data-resize="e" aria-hidden="true"></div>
      <div class="wb-resize-handle wb-resize-s" data-resize="s" aria-hidden="true"></div>
      <div class="wb-resize-handle wb-resize-se" data-resize="se" aria-hidden="true"></div>
    </section>
    """
  end

  attr :tab_chat_panes, :list, default: []
  attr :active_tab_id, :string, default: ""
  attr :socket, :any, default: nil
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: "1"
  attr :from_inbox?, :boolean, default: false
  attr :inbox_filter, :any, default: nil
  attr :hidden_all?, :boolean, default: false

  defp chat_tab_host(assigns) do
    ~H"""
    <div class={if(not @hidden_all?, do: "wb-pane-body")} hidden={@hidden_all?}>
      <div
        :for={chat_pane <- @tab_chat_panes}
        id={"wb-chat-slot-" <> dom_safe_id(chat_pane["id"])}
        class="wb-chat-tab-slot"
        hidden={@hidden_all? or chat_pane["id"] != @active_tab_id}
      >
        <HWeb.SessionLive.PaneComponents.chat_pane
          pane={chat_pane}
          socket={@socket}
          session_id={@session_id}
          conversation_id={@conversation_id}
          from_inbox?={@from_inbox?}
          inbox_filter={@inbox_filter}
        />
      </div>
    </div>
    """
  end

  attr :panes, :map, required: true
  attr :pane_titles, :map, default: %{}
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
                title: resolve_pane_title(pane, assigns.pane_titles),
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
          title={item.title}
        >
          <.icon name={item.icon} class="icon-xs" />
          <span class="wb-mobile-tab-title">{item.title}</span>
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

  defp resolve_pane_title(%{"id" => id} = pane, pane_titles) when is_map(pane_titles) do
    case Map.get(pane_titles, id) do
      title when is_binary(title) and title != "" -> title
      _ -> pane_title(pane)
    end
  end

  defp resolve_pane_title(pane, _pane_titles), do: pane_title(pane)

  defp resolve_tab_target(session_id, conversation_id, _pane_id, %{"kind" => "chat"} = pane) do
    params = pane["params"] || %{}
    sid = non_empty_str(params["session_id"]) || session_id

    cid =
      non_empty_str(params["conversation_id"]) ||
        if(sid == session_id, do: conversation_id, else: "1")

    {sid, cid, "chat"}
  end

  defp resolve_tab_target(session_id, conversation_id, pane_id, _pane),
    do: {session_id, conversation_id, pane_id}

  defp non_empty_str(val) when is_binary(val) and val != "", do: val
  defp non_empty_str(val) when is_integer(val) and val > 0, do: Integer.to_string(val)
  defp non_empty_str(_), do: nil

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

  defp pane_tab_query(%{"kind" => "workspaces", "params" => params}) when is_map(params) do
    %{}
    |> maybe_put_query("env_id", params["env_id"])
    |> maybe_put_query("path", params["path"])
  end

  defp pane_tab_query(%{"kind" => "settings", "params" => params}) when is_map(params) do
    %{}
    |> maybe_put_query("tab", params["tab"])
    |> maybe_put_query("provider", params["provider"])
  end

  defp pane_tab_query(_), do: %{}

  defp maybe_put_query(map, _key, val) when not is_binary(val) or val == "", do: map
  defp maybe_put_query(map, key, val), do: Map.put(map, key, val)
end
