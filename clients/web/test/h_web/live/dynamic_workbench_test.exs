defmodule HWeb.DynamicWorkbenchTest do
  use HWeb.ConnCase, async: false

  alias H.{Daemon, WorkspaceLayout, WorkspacePresets}
  alias H.Provider.Fake

  import Phoenix.LiveViewTest

  defmodule DemoExtensionPane do
    use Phoenix.Component

    def render(assigns) do
      ~H"""
      <div id="demo-ext-pane-body" data-session-id={@pane.session_id}>
        Demo Extension Pane: {@pane.params["label"] || "default"}
      </div>
      """
    end
  end

  defmodule DemoLiveExtensionPane do
    use Phoenix.LiveComponent

    @impl true
    def render(assigns) do
      ~H"""
      <div id={@id} data-live-ext-pane="true">
        Live Extension Component for {@session_id}
      </div>
      """
    end
  end

  defmodule DemoExtensionPage do
    @behaviour HWeb.Extension.Page
    use Phoenix.Component
    import Phoenix.LiveView, only: [push_patch: 2]

    @impl true
    def mount(_params, _session, socket),
      do: {:ok, assign(socket, tab: "overview", filter: "all")}

    @impl true
    def handle_params(params, _uri, socket) do
      tab =
        case Map.get(params, "subpath", []) do
          ["models"] -> "models"
          _ -> "overview"
        end

      {:noreply, assign(socket, tab: tab, filter: params["filter"] || "all")}
    end

    @impl true
    def handle_event("switch_filter", %{"filter" => f}, socket) do
      {:noreply, push_patch(socket, to: "/ext/analytics/models?filter=#{f}")}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <HWeb.Extension.shell title="Analytics" section={@ext_section}>
        <:actions>
          <span id="demo-analytics-badge" class="badge">Indexed 2 sessions</span>
        </:actions>
        <div id="demo-analytics-body" data-tab={@tab} data-filter={@filter}>
          <a id="demo-analytics-models-link" href="/ext/analytics/models">Models</a>
          <button
            id="demo-analytics-filter-btn"
            type="button"
            phx-click="switch_filter"
            phx-value-filter="recent"
          >
            Recent
          </button>
        </div>
      </HWeb.Extension.shell>
      """
    end
  end

  defmodule LegacyPre013Backend do
    @moduledoc false

    alias HWeb.Backend.InVM

    defdelegate list_environments(opts \\ []), to: InVM
    defdelegate list_harnesses(opts \\ []), to: InVM
    defdelegate browse_workspace(params \\ %{}, opts \\ []), to: InVM
    defdelegate stream_workspace(params, emit, opts \\ []), to: InVM
    defdelegate list_files(params \\ %{}, opts \\ []), to: InVM
    defdelegate list_session_files(session_id, params \\ %{}, opts \\ []), to: InVM
    defdelegate list_sessions(params \\ %{}, opts \\ []), to: InVM
    defdelegate change_session_harness(session_id, harness_id, opts \\ []), to: InVM
    defdelegate create_session(params, opts \\ []), to: InVM
    defdelegate read_workspace_agents(env_id, cwd, opts \\ []), to: InVM
    defdelegate save_workspace_agents(env_id, cwd, rev, text, opts \\ []), to: InVM
    defdelegate open_workspace_review(params, opts \\ []), to: InVM
    defdelegate review_workspace(session_id, params \\ %{}, opts \\ []), to: InVM
    defdelegate read_review_file(session_id, path, source, opts \\ []), to: InVM
    defdelegate save_review_file(session_id, path, rev, text, opts \\ []), to: InVM
    defdelegate get_session_detail(session_id, opts \\ []), to: InVM
    defdelegate get_session_tree(session_id, opts \\ []), to: InVM
    defdelegate scan_entries(session_id, cid, params \\ %{}, opts \\ []), to: InVM
    defdelegate get_extension_status(session_id, cid, opts \\ []), to: InVM
    defdelegate list_models(opts \\ []), to: InVM
    defdelegate list_all_stock_models(opts \\ []), to: InVM
    defdelegate deliver_signal(session_id, envelope, opts \\ []), to: InVM
    defdelegate triage_branch(session_id, cid, params, opts \\ []), to: InVM
    defdelegate triage_session(session_id, params, opts \\ []), to: InVM
    defdelegate stop_session(session_id, params \\ %{}, opts \\ []), to: InVM
    defdelegate archive_session(session_id, params \\ %{}, opts \\ []), to: InVM
    defdelegate fork_session(session_id, params, opts \\ []), to: InVM
    defdelegate api_keys(opts \\ []), to: InVM
    defdelegate put_api_key(params, opts \\ []), to: InVM
    defdelegate use_api_key(params, opts \\ []), to: InVM
    defdelegate remove_api_key(params, opts \\ []), to: InVM
    defdelegate discover_logins(opts \\ []), to: InVM
    defdelegate start_login(params, opts \\ []), to: InVM
    defdelegate login_operation(op, params, opts \\ []), to: InVM
    defdelegate add_account(params, opts \\ []), to: InVM
    defdelegate activate_account(params, opts \\ []), to: InVM
    defdelegate remove_account(params, opts \\ []), to: InVM
    defdelegate set_codex_credits(params, opts \\ []), to: InVM
    defdelegate provider_catalog(opts \\ []), to: InVM
    defdelegate stage_provider(params, opts \\ []), to: InVM
    defdelegate remove_provider(params, opts \\ []), to: InVM
    defdelegate subscribe_sessions(pid, opts \\ []), to: InVM
    defdelegate unsubscribe_sessions(opts \\ []), to: InVM
    defdelegate unsubscribe_conversation(session_id, cid, opts \\ []), to: InVM
    defdelegate get_workbench(workbench_id \\ "default", opts \\ []), to: InVM
    defdelegate open_workbench(params \\ %{}, opts \\ []), to: InVM
    defdelegate update_workbench(workbench_id, action_args, opts \\ []), to: InVM
    defdelegate subscribe_workbench(workbench_id, subscriber_pid, opts \\ []), to: InVM
    defdelegate unsubscribe_workbench(workbench_id, opts \\ []), to: InVM

    def list_workspace_presets(_opts \\ []), do: {:error, :not_found}
    def save_workspace_preset(_params, _opts \\ []), do: {:error, :not_found}
    def set_default_workspace_preset(_preset_id, _opts \\ []), do: {:error, :not_found}
    def delete_workspace_preset(_preset_id, _opts \\ []), do: {:error, :not_found}

    def execute_command(_session_id, %{"command" => "workspace"}, _opts) do
      {:error, {:bad_request, "command: must be one of submit, fork, configure"}}
    end

    def execute_command(session_id, envelope, opts) do
      InVM.execute_command(session_id, envelope, opts)
    end

    def subscribe_conversation(session_id, cid, subscriber_pid, last_event_id \\ nil, opts \\ []) do
      case InVM.subscribe_conversation(session_id, cid, subscriber_pid, last_event_id, opts) do
        {:ok, {:snapshot, seq, json_bin}} ->
          stripped =
            json_bin
            |> JSON.decode!()
            |> update_in(["docs"], fn
              docs when is_map(docs) -> Map.delete(docs, "workspace")
              other -> other
            end)
            |> JSON.encode_to_iodata!()
            |> IO.iodata_to_binary()

          {:ok, {:snapshot, seq, stripped}}

        other ->
          other
      end
    end
  end

  test "renders default 4-pane modular workbench without duplicate headers, legacy drawer, or move menu, and supports tiling/floating persistence",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "notes.md"), "# Dynamic Notes\n\nHello workbench.\n")
    File.mkdir_p!(Path.join(ctx.projects_dir, "src"))
    File.write!(Path.join(ctx.projects_dir, "src/app.ex"), "defmodule App do end\n")

    prev_exts = Application.get_env(:harness_web, :web_extensions)

    ext_spec = %{
      ext_id: "acme.board",
      panes: [
        %{
          id: "board",
          title: "Task Board",
          module: DemoExtensionPane,
          function: :render,
          kind: :component,
          description: "Project board"
        },
        %{
          id: "live-board",
          title: "Live Board",
          module: DemoLiveExtensionPane,
          function: :render,
          kind: :live_component,
          description: "Live component board"
        }
      ]
    }

    Application.put_env(:harness_web, :web_extensions, [ext_spec])

    on_exit(fn ->
      if is_nil(prev_exts),
        do: Application.delete_env(:harness_web, :web_extensions),
        else: Application.put_env(:harness_web, :web_extensions, prev_exts)
    end)

    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    # Default 4-pane modularized layout: chat + sidebar + conversations + inbox.
    assert has_element?(
             view,
             "#session-workbench[data-multi-pane=true][phx-hook=WorkbenchHeaderProximity]"
           )

    assert has_element?(view, "#session-app-bar:not([phx-hook])")
    refute has_element?(view, "#session-layout-button")
    refute has_element?(view, "#session-layout-menu")
    assert has_element?(view, "#app-menu-button[popovertarget=app-menu]")
    assert has_element?(view, "#wb-pane-chat[data-pane-kind=chat]")
    assert has_element?(view, "#wb-pane-sidebar[data-pane-kind=sidebar]")
    assert has_element?(view, "#wb-pane-conversations[data-pane-kind=conversations]")
    assert has_element?(view, "#wb-pane-inbox[data-pane-kind=inbox]")

    # No legacy slide-over drawer toggle, no 4-arrow move menu, no duplicate inner headers.
    refute has_element?(view, "#session-details-button")
    refute has_element?(view, "[data-session-sidebar-toggle]")
    refute has_element?(view, ".wb-move-menu")
    refute has_element?(view, ~s(button[title="Move or dock pane"]))
    refute has_element?(view, "aside#session-details header")
    refute has_element?(view, "#session-conversations-pane h3")
    refute has_element?(view, "#session-inbox-switcher h3")

    # Unified #app-menu lists Inbox on top, Open pane, collapsible Layout presets, and Sign out last.
    assert has_element?(view, "#app-menu #wb-add-workspaces-pane", "Workspaces")
    assert has_element?(view, "#app-menu #wb-add-files-pane", "File browser")
    assert has_element?(view, "#app-menu #wb-add-preview-pane", "File preview")
    assert has_element?(view, "#app-menu #wb-add-sidebar-pane", "Session details")
    assert has_element?(view, "#app-menu #wb-add-conversations-pane", "Conversations")
    assert has_element?(view, "#app-menu #wb-add-inbox-pane", "Sessions")
    assert has_element?(view, "#app-menu #wb-add-settings-pane", "Settings")
    assert has_element?(view, "#app-menu #wb-add-ext-acme-board-board", "Task Board")
    assert has_element?(view, ~s(#app-menu a[href="/inbox"]), "Inbox")

    assert has_element?(
             view,
             "#app-menu details#wb-presets-disclosure[phx-hook=WorkbenchPresetsDisclosure] > summary#wb-presets-summary",
             "Layout presets"
           )

    refute has_element?(view, ~s(#app-menu a[href="/settings"]))
    refute has_element?(view, "#app-menu #wb-open-chat-tab")
    assert has_element?(view, "#app-menu #app-logout-submit", "Sign out")

    menu_html = view |> element("#app-menu") |> render()
    {inbox_idx, _} = :binary.match(menu_html, "<span>Inbox</span>")
    {open_pane_idx, _} = :binary.match(menu_html, "Open pane")
    {presets_idx, _} = :binary.match(menu_html, "Layout presets")
    {signout_idx, _} = :binary.match(menu_html, "<span>Sign out</span>")
    assert inbox_idx < open_pane_idx
    assert open_pane_idx < presets_idx
    assert presets_idx < signout_idx

    # Switch to Focused Chat preset for clean single-pane mode without pane headers.
    view |> element("#wb-preset-focused-chat") |> render_click()
    assert has_element?(view, "#session-workbench[data-multi-pane=false]")
    refute has_element?(view, "#wb-pane-chat .wb-pane-header")

    # Open file browser pane via Layout menu.
    view |> element("#wb-add-files-pane") |> render_click()
    assert has_element?(view, "#session-workbench[data-multi-pane=true]")
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(view, ~s(#wb-pane-files button[phx-value-path="notes.md"]))

    # Clicking a file inside FileBrowserComponent opens/updates the file_preview pane next to chat.
    view
    |> element(~s(#wb-pane-files button[phx-click="review_open"][phx-value-path="notes.md"]))
    |> render_click()

    _ = :sys.get_state(view.pid)
    assert has_element?(view, ~s(#wb-pane-preview[data-pane-kind=file_preview]))
    assert has_element?(view, ~s(#session-file-review[data-review-file="notes.md"]))

    # Open sidebar as a dynamic pane.
    view |> element("#wb-add-sidebar-pane") |> render_click()
    assert has_element?(view, "#wb-pane-sidebar[data-pane-kind=sidebar]")
    assert has_element?(view, "#wb-pane-sidebar aside#session-details")

    # Open function-component and LiveComponent extension panes.
    view |> element("#wb-add-ext-acme-board-board") |> render_click()
    assert has_element?(view, "#demo-ext-pane-body", "Demo Extension Pane: default")

    view |> element("#wb-add-ext-acme-board-live-board") |> render_click()
    assert has_element?(view, "[data-live-ext-pane=true]", "Live Extension Component for #{sid}")

    # 2D move (vertical col split), swap, resize, float, geometry update, and dock.
    render_hook(view, "wb_move_pane", %{
      "pane_id" => "preview",
      "target_pane_id" => "chat",
      "side" => "bottom",
      "ratio" => 0.65
    })

    assert has_element?(view, ".wb-split-col")

    render_hook(view, "wb_swap_panes", %{
      "pane_id" => "preview",
      "target_pane_id" => "chat"
    })

    # Resize the root split and verify ratio persists.
    split_id =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".wb-splitter")
      |> LazyHTML.attribute("data-split-id")
      |> hd()

    render_hook(view, "wb_resize_split", %{"split_id" => split_id, "ratio" => 0.33})
    assert has_element?(view, ~s(#wb-splitter-#{split_id}[data-ratio="0.33"]))

    # Float the preview pane and update its geometry.
    render_hook(view, "wb_float_pane", %{"pane_id" => "preview"})
    assert has_element?(view, "#wb-float-preview[role=dialog]")

    render_hook(view, "wb_float_geometry", %{
      "pane_id" => "preview",
      "x" => 140,
      "y" => 96,
      "w" => 700,
      "h" => 520
    })

    assert has_element?(
             view,
             ~s(#wb-float-preview[data-x="140"][data-y="96"][data-w="700"][data-h="520"])
           )

    # Reload the page and verify layout persisted in {:session, "workspace"}.
    {:ok, reloaded, _} = live(conn, ~p"/sessions/#{sid}")
    assert has_element?(reloaded, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(reloaded, "#wb-pane-sidebar[data-pane-kind=sidebar]")
    assert has_element?(reloaded, "#demo-ext-pane-body")
    assert has_element?(reloaded, ~s(#wb-float-preview[data-x="140"][data-w="700"]))
    assert has_element?(reloaded, ~s(#wb-splitter-#{split_id}[data-ratio="0.33"]))

    # Dock floating pane back into tiled tree and close sidebar pane completely.
    render_hook(reloaded, "wb_dock_pane", %{"pane_id" => "preview", "side" => "right"})
    refute has_element?(reloaded, "#wb-float-preview")
    assert has_element?(reloaded, "#wb-pane-preview[data-pane-kind=file_preview]")

    render_hook(reloaded, "wb_close_pane", %{"pane_id" => "sidebar"})
    refute has_element?(reloaded, "#wb-pane-sidebar")
    refute has_element?(reloaded, "aside#session-details")
  end

  test "supports per-pane internal tabs: tabbing panes together, switching tabs, closing one tab, and detaching a tab",
       ctx do
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    # Tab "conversations" into "sidebar" leaf group.
    render_hook(view, "wb_tab_pane", %{
      "pane_id" => "conversations",
      "target_pane_id" => "sidebar"
    })

    # Active tab is now "conversations", with both tabs visible in the same header.
    assert has_element?(view, ~s(#wb-pane-conversations[data-tab-count="2"]))
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="sidebar"]))
    assert has_element?(view, ~s(.wb-tab.is-active[data-tab-pane-id="conversations"]))
    assert has_element?(view, "#wb-pane-conversations #branches-list")

    # Click the "sidebar" tab to activate it.
    view
    |> element(~s(.wb-tab[data-tab-pane-id="sidebar"] .wb-tab-btn))
    |> render_click()

    assert has_element?(view, ~s(#wb-pane-sidebar[data-tab-count="2"]))
    assert has_element?(view, ~s(.wb-tab.is-active[data-tab-pane-id="sidebar"]))
    assert has_element?(view, "#wb-pane-sidebar aside#session-details")

    # Tab "inbox" into the same leaf too (now 3 tabs: sidebar, conversations, inbox).
    render_hook(view, "wb_tab_pane", %{
      "pane_id" => "inbox",
      "target_pane_id" => "sidebar"
    })

    assert has_element?(view, ~s(#wb-pane-inbox[data-tab-count="3"]))

    # Detach "inbox" back out to the bottom via wb_move_pane.
    render_hook(view, "wb_move_pane", %{
      "pane_id" => "inbox",
      "target_pane_id" => "sidebar",
      "side" => "bottom"
    })

    assert has_element?(view, ~s(#wb-pane-inbox[data-tab-count="1"]))
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="conversations"]))

    # Close only the "conversations" tab without collapsing "sidebar".
    view
    |> element(~s(.wb-tab[data-tab-pane-id="conversations"] .wb-tab-close))
    |> render_click()

    refute has_element?(view, ~s(.wb-tab[data-tab-pane-id="conversations"]))
    assert has_element?(view, ~s(#wb-pane-sidebar[data-tab-count="1"]))
    assert has_element?(view, "#wb-pane-sidebar aside#session-details")

    # Reload and verify tab removal persisted.
    {:ok, reloaded, _} = live(conn, ~p"/sessions/#{sid}")
    refute has_element?(reloaded, "#wb-pane-conversations")
    assert has_element?(reloaded, "#wb-pane-sidebar")
    assert has_element?(reloaded, "#wb-pane-inbox")
  end

  test "inbox pane filters between this folder and all folders, switches triage modes, and persists params",
       ctx do
    other_dir = Path.join(ctx.tmp_root, "other-project")
    File.mkdir_p!(other_dir)

    {:ok, %{session: current}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Current Work"}, ctx.daemon_opts)

    {:ok, %{session: peer}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Peer In Folder"}, ctx.daemon_opts)

    {:ok, %{session: elsewhere}} =
      Daemon.create_session(%{cwd: other_dir, title: "Elsewhere Session"}, ctx.daemon_opts)

    {:ok, _} =
      Daemon.triage_session(peer.session_id, %{"needs_attention" => true}, ctx.daemon_opts)

    {:ok, _} =
      Daemon.triage_session(elsewhere.session_id, %{"needs_attention" => false}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{current.session_id}")

    # Default inbox pane is scoped to "folder" and mode "all".
    assert has_element?(
             view,
             ~s(#session-inbox-switcher[data-inbox-scope="folder"][data-inbox-mode="all"])
           )

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{current.session_id}"])
           )

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{peer.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{elsewhere.session_id}"])
           )

    # Switch to "All folders" scope — elsewhere session appears with workspace header.
    view |> element("#inbox-scope-all") |> render_click()
    assert has_element?(view, ~s(#session-inbox-switcher[data-inbox-scope="all"]))

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{elsewhere.session_id}"])
           )

    # Switch mode to "Attention" — only attention-marked peer session matches.
    view |> element("#inbox-mode-attention") |> render_click()
    assert has_element?(view, ~s(#session-inbox-switcher[data-inbox-mode="attention"]))

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{peer.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{elsewhere.session_id}"])
           )

    # Reload and verify inbox pane params persisted.
    {:ok, reloaded, _} = live(conn, ~p"/sessions/#{current.session_id}")

    assert has_element?(
             reloaded,
             ~s(#session-inbox-switcher[data-inbox-scope="all"][data-inbox-mode="attention"])
           )
  end

  test "Review files menu button and /review slash command open review workbench panes in-place",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "README.md"), "# Readme\n")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")
    refute has_element?(view, "#wb-pane-files")
    refute has_element?(view, "#wb-pane-preview")

    # Clicking #session-review-link opens file_browser + file_preview panes inside the session workbench.
    view |> element("#session-review-link") |> render_click()
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(view, "#wb-pane-preview[data-pane-kind=file_preview]")
    assert has_element?(view, ~s(#wb-pane-files button[phx-value-path="README.md"]))

    # Reset back to default and verify bare `/review` slash command opens the workbench panes in-place too.
    view |> element("#wb-reset-layout") |> render_click()
    refute has_element?(view, "#wb-pane-files")
    refute has_element?(view, "#wb-pane-preview")

    chat_child(view) |> form("#composer-form", %{content: "/review"}) |> render_submit()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(view, "#wb-pane-preview[data-pane-kind=file_preview]")
  end

  test "live workspace commands and H.Tools.Workspace update connected SessionLive over PubSub without reload",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "XYZ.md"), "# XYZ Spec\n\nSynced live.\n")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}?wb=default")
    refute has_element?(view, "#wb-pane-preview")

    # External workbench update (as from another client or coordinator).
    assert {:ok, _wire} =
             Daemon.update_workbench(
               "default",
               %{
                 "action" => "open_pane",
                 "kind" => "file_preview",
                 "params" => %{"path" => "XYZ.md"}
               },
               ctx.daemon_opts
             )

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-preview[data-pane-kind=file_preview]")
    assert has_element?(view, ~s(#session-file-review[data-review-file="XYZ.md"]))

    # Also verify H.Tools.Workspace execution from a model tool call updates the live DOM.
    File.write!(Path.join(ctx.projects_dir, "ABC.md"), "# ABC Spec\n")
    assert {:ok, _} = Daemon.subscribe_conversation(sid, 1, self(), nil, ctx.daemon_opts)

    Fake.push_step(
      ctx.fake,
      {:reply, [],
       %{
         content: [%{type: "text", text: "Opening ABC.md"}],
         tool_calls: [
           %{
             id: "call-ws-1",
             name: "workspace",
             arguments: %{"op" => "open_pane", "kind" => "file_preview", "path" => "ABC.md"}
           }
         ],
         finish_reason: "tool_calls"
       }}
    )

    Fake.push_step(ctx.fake, {:reply, [], %{content: "Opened ABC.md in the preview pane."}})

    chat_child(view) |> form("#composer-form", %{content: "Open ABC.md"}) |> render_submit()

    await_commit_containing("Opened ABC.md in the preview pane.")
    _ = :sys.get_state(view.pid)
    assert has_element?(view, ~s(#session-file-review[data-review-file="ABC.md"]))
  end

  test "applies built-in presets, saves a custom preset, sets default for new sessions, and deletes it",
       ctx do
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    # Apply built-in Review Workbench preset.
    view |> element("#wb-preset-review-workbench") |> render_click()
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(view, "#wb-pane-chat[data-pane-kind=chat]")
    assert has_element?(view, "#wb-pane-preview[data-pane-kind=file_preview]")

    # Apply built-in Chat + Files preset.
    view |> element("#wb-preset-chat-and-files") |> render_click()
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    refute has_element?(view, "#wb-pane-preview")

    # Add sidebar too and save as custom default preset.
    view |> element("#wb-add-sidebar-pane") |> render_click()
    assert has_element?(view, "#wb-pane-sidebar[data-pane-kind=sidebar]")

    view
    |> form("#wb-save-preset-form", %{"name" => "My Coding Desk", "set_default" => "true"})
    |> render_submit()

    assert has_element?(view, "#wb-preset-my-coding-desk", "My Coding Desk")
    assert has_element?(view, "#wb-preset-default-my-coding-desk[aria-pressed=true]")

    # Create a brand new session and verify it inherits the saved default layout!
    {:ok, %{session: next_session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)

    {:ok, next_view, _} = live(conn, ~p"/sessions/#{next_session.session_id}")
    assert has_element?(next_view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(next_view, "#wb-pane-chat[data-pane-kind=chat]")
    assert has_element?(next_view, "#wb-pane-sidebar[data-pane-kind=sidebar]")

    # Delete the custom preset and verify default falls back to built-in "default".
    view |> element("#wb-preset-delete-my-coding-desk") |> render_click()
    refute has_element?(view, "#wb-preset-my-coding-desk")

    assert {:ok, %{default_preset_id: "default"}} =
             WorkspacePresets.list_presets(ctx.daemon_opts)

    # Reset layout restores the 4-pane default layout.
    view |> element("#wb-reset-layout") |> render_click()
    assert has_element?(view, "#session-workbench[data-multi-pane=true]")
    assert has_element?(view, "#wb-pane-sidebar[data-pane-kind=sidebar]")
    assert has_element?(view, "#wb-pane-conversations[data-pane-kind=conversations]")
    assert has_element?(view, "#wb-pane-inbox[data-pane-kind=inbox]")
    assert WorkspaceLayout.from_doc(nil)["preset_id"] == "default"
  end

  test "exclusive browser tab (PaneLive) renders preview, files, sidebar, conversations, inbox, chat, and receives live updates",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "notes.md"), "# Tab Notes\n\nLive sync.\n")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # Preview tab via direct URL query param (?path=notes.md).
    {:ok, preview_view, _} = live(conn, ~p"/sessions/#{sid}/panes/preview?path=notes.md")
    assert has_element?(preview_view, "#pane-exclusive[data-pane-id=preview]")
    assert has_element?(preview_view, ~s(#session-file-review[data-review-file="notes.md"]))

    assert has_element?(
             preview_view,
             ~s(#pane-session-link[href="/sessions/#{sid}/conversations/1"])
           )

    # Files tab via direct virtual ID; clicking a file patches into preview.
    {:ok, files_view, _} = live(conn, ~p"/sessions/#{sid}/panes/files")

    assert has_element?(
             files_view,
             ~s(button[phx-click="review_open"][phx-value-path="notes.md"])
           )

    files_view
    |> element(~s(button[phx-click="review_open"][phx-value-path="notes.md"]))
    |> render_click()

    assert_patched(
      files_view,
      ~p"/sessions/#{sid}/conversations/1/panes/preview?#{%{path: "notes.md", source: "working"}}"
    )

    assert has_element?(files_view, ~s(#session-file-review[data-review-file="notes.md"]))

    # Sidebar tab renders session details interactively without duplicate header.
    {:ok, sidebar_view, _} = live(conn, ~p"/sessions/#{sid}/panes/sidebar")
    assert has_element?(sidebar_view, "aside#session-details")
    refute has_element?(sidebar_view, "aside#session-details header")
    assert has_element?(sidebar_view, "#session-details .session-id-label", "id: #{sid}")

    # Conversations tab renders branches list.
    {:ok, conv_view, _} = live(conn, ~p"/sessions/#{sid}/panes/conversations")
    assert has_element?(conv_view, "#pane-exclusive[data-pane-id=conversations]")
    assert has_element?(conv_view, "#session-conversations-pane #branches-list")

    # Inbox tab renders sessions switcher and supports scope toggling.
    {:ok, inbox_view, _} = live(conn, ~p"/sessions/#{sid}/panes/inbox")
    assert has_element?(inbox_view, "#pane-exclusive[data-pane-id=inbox]")
    assert has_element?(inbox_view, ~s(#session-inbox-switcher[data-inbox-scope="folder"]))
    inbox_view |> element("#inbox-scope-all") |> render_click()
    assert has_element?(inbox_view, ~s(#session-inbox-switcher[data-inbox-scope="all"]))

    # Chat tab receives live conversation commits over PubSub.
    {:ok, chat_view, _} = live(conn, ~p"/sessions/#{sid}/conversations/1/panes/chat")
    assert has_element?(chat_view, "#session-main #composer-form")

    assert {:ok, _} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "pane-live-sync",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Synced to exclusive chat tab"}
               },
               ctx.daemon_opts
             )

    _ = :sys.get_state(chat_view.pid)
    assert has_element?(chat_view, "#entries-stream", "Synced to exclusive chat tab")

    # Unauthenticated request to PaneLive redirects to /login.
    unauth_conn = get(build_conn(), "/sessions/#{sid}/panes/preview?path=notes.md")

    assert redirected_to(unauth_conn) ==
             HWeb.Auth.login_path("/sessions/#{sid}/panes/preview?path=notes.md")
  end

  test "supports multi-session & multi-branch tabs and side-by-side chat panes with session/branch tab titles and isolated DOM IDs",
       ctx do
    {:ok, %{session: primary}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "artifacts"}, ctx.daemon_opts)

    {:ok, %{session: secondary}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "billing-refactor"}, ctx.daemon_opts)

    # Seed messages in both sessions and fork a second branch on the primary session.
    assert {:ok, _} =
             Daemon.execute_command(
               primary.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-primary",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Primary transcript message"}
               },
               ctx.daemon_opts
             )

    assert {:ok, %{items: [primary_entry]}} =
             Daemon.scan_entries(primary.session_id, "1", %{"order" => "asc"}, ctx.daemon_opts)

    assert {:ok, %{conversation_id: branch_cid}} =
             Daemon.execute_command(
               primary.session_id,
               %{
                 "version" => 1,
                 "request_id" => "fork-primary-b2",
                 "conversation_id" => 1,
                 "command" => "fork",
                 "args" => %{"at_entry_id" => primary_entry.id}
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               secondary.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-secondary",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Secondary transcript message"}
               },
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{primary.session_id}/conversations/1")

    # Primary chat tab omits the active session title already shown in the top app bar.
    assert has_element?(view, "#session-app-bar .app-bar-title", "artifacts")
    refute has_element?(view, "#wb-active-context-indicator")
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-title), "Chat")

    # Open secondary session as a tab from the Sessions (inbox) pane quick-action button.
    view
    |> element(
      ~s(#session-sidebar-inbox-tree button[phx-click="wb_open_session_pane"][phx-value-session_id="#{secondary.session_id}"][phx-value-position="tab"])
    )
    |> render_click()

    sec_pane_id = "chat:#{secondary.session_id}"
    sec_dom_id = "wb-chat-live-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    sec_prefix = "emb-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    # Now secondary ("billing-refactor") is the active session in the top app bar:
    # inactive tab ("artifacts") displays its session title, while active root branch tab displays "Chat".
    assert has_element?(view, "#session-app-bar .app-bar-title", "billing-refactor")
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-title), "artifacts")

    assert has_element?(
             view,
             ~s(.wb-tab.is-active[data-tab-pane-id="#{sec_pane_id}"] .wb-tab-title),
             "Chat"
           )

    sec_child = find_live_child(view, sec_dom_id)
    assert sec_child != nil
    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Secondary transcript message")
    assert has_element?(sec_child, "##{sec_prefix}composer-form")

    # Contextual panes now track the focused secondary chat tab!
    assert has_element?(
             view,
             ~s(#session-workbench[data-active-session-id="#{secondary.session_id}"])
           )

    # Switch focus back to the primary "chat" tab so contextual panes track primary ("artifacts")
    # and the inactive secondary tab displays its session title ("billing-refactor").
    view
    |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn))
    |> render_click()

    assert has_element?(view, "#session-app-bar .app-bar-title", "artifacts")
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-title), "Chat")

    assert has_element?(
             view,
             ~s(.wb-tab[data-tab-pane-id="#{sec_pane_id}"] .wb-tab-title),
             "billing-refactor"
           )

    assert has_element?(
             view,
             ~s(.wb-mobile-tab-btn[title="billing-refactor"] .wb-mobile-tab-title),
             "billing-refactor"
           )

    assert has_element?(
             view,
             ~s(#session-workbench[data-active-session-id="#{primary.session_id}"])
           )

    # Open primary's forked branch side-by-side via conversations pane quick-action button
    # (and verify the action is also exposed inside the branch overflow popover menu).
    assert has_element?(
             view,
             ~s(#branches-list .row-actions-popover button[role="menuitem"][phx-click="wb_open_session_pane"][phx-value-conversation_id="#{branch_cid}"][phx-value-position="right"]),
             "Open side by side"
           )

    view
    |> element(
      ~s(#branches-list .wb-row-quick-actions button[phx-click="wb_open_session_pane"][phx-value-conversation_id="#{branch_cid}"][phx-value-position="right"])
    )
    |> render_click()

    branch_pane_id = "chat:#{primary.session_id}:#{branch_cid}"
    branch_dom_id = "wb-chat-live-" <> String.replace(branch_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    branch_prefix = "emb-" <> String.replace(branch_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    assert has_element?(
             view,
             ~s(.wb-tab[data-tab-pane-id="#{branch_pane_id}"] .wb-tab-title),
             "##{branch_cid}"
           )

    refute render(view) =~ "artifacts · ##{branch_cid}"

    # Renaming the branch displays only the branch title ("Phase 1 follow-up"),
    # without repeating the active session title ("artifacts").
    render_hook(view, "triage_branch", %{
      "sid" => primary.session_id,
      "cid" => to_string(branch_cid),
      "title" => "Phase 1 follow-up"
    })

    assert has_element?(
             view,
             ~s(.wb-tab[data-tab-pane-id="#{branch_pane_id}"] .wb-tab-title),
             "Phase 1 follow-up"
           )

    refute render(view) =~ "artifacts · Phase 1 follow-up"

    assert has_element?(
             view,
             ~s(#session-workbench[data-active-session-id="#{primary.session_id}"][data-active-conversation-id="#{branch_cid}"])
           )

    # Switch focus back to primary branch #1 so primary #1 AND side-by-side branch #branch_cid are visible simultaneously!
    view
    |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn))
    |> render_click()

    assert has_element?(view, "#entries-stream", "Primary transcript message")
    assert has_element?(view, "#composer-form")

    branch_child = find_live_child(view, branch_dom_id)
    assert branch_child != nil

    assert has_element?(
             branch_child,
             "##{branch_prefix}entries-stream",
             "Primary transcript message"
           )

    assert has_element?(branch_child, "##{branch_prefix}composer-form")

    # Ensure zero duplicate IDs across primary and embedded session panes.
    assert has_element?(view, "##{branch_prefix}session-main")
    assert has_element?(view, "#session-main")

    # Closing the secondary session tab leaves the primary session intact.
    view
    |> element(~s(.wb-tab[data-tab-pane-id="#{sec_pane_id}"] .wb-tab-close))
    |> render_click()

    refute has_element?(view, ~s(.wb-tab[data-tab-pane-id="#{sec_pane_id}"]))
    assert has_element?(view, "#wb-pane-chat #session-main")
  end

  test "opens Workspaces and bridged extension pages (Analytics) as interactive embedded workbench panes",
       ctx do
    prev_exts = Application.get_env(:harness_web, :web_extensions)

    ext_spec = %{
      ext_id: "analytics",
      pages: [%{slug: "analytics", module: DemoExtensionPage, title: "Analytics"}]
    }

    Application.put_env(:harness_web, :web_extensions, [ext_spec])

    on_exit(fn ->
      if is_nil(prev_exts),
        do: Application.delete_env(:harness_web, :web_extensions),
        else: Application.put_env(:harness_web, :web_extensions, prev_exts)
    end)

    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Main Desk"}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{session.session_id}")

    # Unified #app-menu exposes both Workspaces and auto-bridged Analytics page pane!
    assert has_element?(view, "#app-menu #wb-add-workspaces-pane", "Workspaces")
    assert has_element?(view, "#app-menu #wb-add-ext-analytics-analytics", "Analytics")

    # Open Workspaces as a workbench pane.
    view |> element("#wb-add-workspaces-pane") |> render_click()
    assert has_element?(view, "#wb-pane-workspaces[data-pane-kind=workspaces]")

    ws_child = find_live_child(view, "wb-ws-live-workspaces")
    assert ws_child != nil
    assert has_element?(ws_child, "#wb-ws-workspaces-workspace-path-input")
    refute has_element?(ws_child, "header.app-bar")

    # Open Analytics as an interactive embedded page pane.
    view |> element("#wb-add-ext-analytics-analytics") |> render_click()
    assert has_element?(view, "#wb-pane-ext-analytics-analytics[data-pane-kind=extension]")

    ext_child = find_live_child(view, "wb-ext-ext-analytics-analytics-page")
    assert ext_child != nil
    assert has_element?(ext_child, "#demo-analytics-badge", "Indexed 2 sessions")

    assert has_element?(
             ext_child,
             ~s(#demo-analytics-body[data-tab="overview"][data-filter="all"])
           )

    refute has_element?(ext_child, "header.app-bar")

    # Embedded ext_embedded_patch switches tabs in-memory without crashing SessionLive!
    render_hook(ext_child, "ext_embedded_patch", %{"to" => "/ext/analytics/models"})
    assert has_element?(ext_child, ~s(#demo-analytics-body[data-tab="models"]))

    # Extension handle_event returning push_patch is intercepted cleanly in-memory too!
    ext_child |> element("#demo-analytics-filter-btn") |> render_click()

    assert has_element?(
             ext_child,
             ~s(#demo-analytics-body[data-tab="models"][data-filter="recent"])
           )
  end

  test "opens Settings, Agent settings, and Slash help as workbench panes, supports in-place provider editing, preserves floating placement, and enforces safe return_to",
       ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: ["work"]})
    daemon_opts = Keyword.put(ctx.daemon_opts, :accounts, accounts)
    Application.put_env(:harness_web, :daemon_opts, daemon_opts)

    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Settings Desk"}, daemon_opts)

    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    # Open global Settings pane from #app-menu
    view |> element("#wb-add-settings-pane") |> render_click()
    assert has_element?(view, "#wb-pane-settings[data-pane-kind=settings]")

    settings_child = find_live_child(view, "wb-settings-live-settings")
    assert settings_child != nil
    assert has_element?(settings_child, "#account-settings")
    refute has_element?(settings_child, "header.app-bar")

    # Switch tabs inside embedded SettingsPaneLive
    settings_child |> element("#accounts-tab-keys") |> render_click()

    assert has_element?(
             settings_child,
             ~s(#accounts-tab-keys[aria-selected="true"])
           )

    assert has_element?(
             settings_child,
             ~s(#save-api-key input[name="return_to"][value="/sessions/#{sid}/conversations/1"])
           )

    settings_child |> element("#accounts-tab-codex") |> render_click()

    assert has_element?(
             settings_child,
             ~s(#accounts-tab-codex[aria-selected="true"])
           )

    settings_child |> element("#accounts-tab-catalogue") |> render_click()

    assert has_element?(
             settings_child,
             ~s(#accounts-tab-catalogue[aria-selected="true"])
           )

    # Open Add custom provider in-place without leaving the session
    assert has_element?(settings_child, "button#add-custom-provider-link")
    settings_child |> element("#add-custom-provider-link") |> render_click()
    assert has_element?(settings_child, "#provider-edit-page #provider-config-form")

    assert has_element?(
             settings_child,
             ~s(#provider-config-form input[name="return_to"][value="/sessions/#{sid}/conversations/1"])
           )

    settings_child |> element("#provider-edit-back-btn") |> render_click()
    assert has_element?(settings_child, "#account-settings")

    # Float Settings, switch back to Chat, then click Settings in #app-menu again:
    # must reactivate existing floating window in-place rather than docking/resetting.
    view
    |> element(~s(#wb-pane-settings button[phx-click="wb_float_pane"]))
    |> render_click()

    assert has_element?(view, ".wb-floating-layer #wb-pane-settings")

    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    assert has_element?(view, "#session-workbench[data-active-pane=chat]")

    view |> element("#wb-add-settings-pane") |> render_click()
    assert has_element?(view, ".wb-floating-layer #wb-pane-settings")
    assert has_element?(view, "#session-workbench[data-active-pane=settings]")

    # Float Agent settings, focus chat, then click #session-agent-settings again -> stays floating
    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, "#wb-pane-agent-options #agent-options")

    view
    |> element(~s(#wb-pane-agent-options button[phx-click="wb_float_pane"]))
    |> render_click()

    assert has_element?(view, ".wb-floating-layer #wb-pane-agent-options")

    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    assert has_element?(view, "#session-workbench[data-active-pane=chat]")

    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, ".wb-floating-layer #wb-pane-agent-options")
    assert has_element?(view, "#session-workbench[data-active-pane=agent-options]")

    # /help opens the slash_help workbench pane instead of a legacy <dialog>
    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    chat_child(view) |> form("#composer-form", %{content: "/help"}) |> render_submit()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-slash-help[data-pane-kind=slash_help]")
    assert has_element?(view, "#slash-commands-help #slash-commands-help-list")
    refute has_element?(view, "dialog#slash-commands-help")

    # Exclusive PaneLive supports the new virtual pane kinds
    {:ok, settings_pane_view, _} = live(conn, ~p"/sessions/#{sid}/panes/settings")
    assert has_element?(settings_pane_view, "#pane-exclusive[data-pane-id=settings]")
    assert find_live_child(settings_pane_view, "wb-settings-live-settings") != nil

    {:ok, help_pane_view, _} = live(conn, ~p"/sessions/#{sid}/panes/slash-help")
    assert has_element?(help_pane_view, "#slash-commands-help-list")

    # Safe return_to redirects on AccountKeyController and ProviderConfigController
    session_return = "/sessions/#{sid}/conversations/1"

    conn_ok =
      post(conn, ~p"/settings/accounts/keys", %{
        "provider" => "invalid",
        "source" => "default",
        "api_key" => "sk-test",
        "return_to" => session_return
      })

    assert redirected_to(conn_ok) == session_return

    conn_evil =
      post(conn, ~p"/settings/accounts/keys", %{
        "provider" => "invalid",
        "source" => "default",
        "api_key" => "sk-test",
        "return_to" => "//evil.example/phish"
      })

    assert redirected_to(conn_evil) == ~p"/settings/accounts"

    conn_other =
      post(conn, ~p"/settings/providers/remove", %{
        "provider_id" => "missing",
        "revision" => "0",
        "return_to" => "/inbox"
      })

    assert redirected_to(conn_other) == ~p"/settings"

    conn_prov_ok =
      post(conn, ~p"/settings/providers/remove", %{
        "provider_id" => "missing",
        "revision" => "0",
        "return_to" => session_return
      })

    assert redirected_to(conn_prov_ok) == session_return
  end

  test "session entry and branch switching focus primary chat instead of trapping mobile/tabbed views on inbox, conversations, or session_tree",
       ctx do
    {:ok, %{session: artifacts}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "artifacts"}, ctx.daemon_opts)

    {:ok, %{session: peer}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "peer-session"}, ctx.daemon_opts)

    assert {:ok, _} =
             Daemon.execute_command(
               artifacts.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-artifacts-b1",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Artifacts root branch message"}
               },
               ctx.daemon_opts
             )

    {:ok, %{items: [root_entry]}} =
      Daemon.scan_entries(artifacts.session_id, 1, %{}, ctx.daemon_opts)

    assert {:ok, %{conversation_id: branch_cid}} =
             Daemon.execute_command(
               artifacts.session_id,
               %{
                 "version" => 1,
                 "request_id" => "fork-artifacts-b2",
                 "conversation_id" => 1,
                 "command" => "fork",
                 "args" => %{"at_entry_id" => root_entry.id}
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               artifacts.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-artifacts-b2",
                 "conversation_id" => branch_cid,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Artifacts second branch message"}
               },
               ctx.daemon_opts
             )

    # Persist "inbox" as active_pane_id AND tab "conversations" over "chat" so "chat" is hidden!
    assert {:ok, _} =
             Daemon.open_workbench(
               %{"workbench_id" => "default", "session_id" => artifacts.session_id},
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.update_workbench(
               "default",
               %{
                 "action" => "tab_pane",
                 "pane_id" => "conversations",
                 "target_pane_id" => "chat",
                 "focus" => true
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.update_workbench(
               "default",
               %{"action" => "focus_pane", "pane_id" => "inbox"},
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # 1. Opening /sessions/:sid directly focuses and activates primary "chat" immediately!
    {:ok, view, _} = live(conn, ~p"/sessions/#{artifacts.session_id}")
    assert has_element?(view, "#session-workbench[data-active-pane=chat]")
    assert has_element?(view, ~s(#wb-pane-chat[data-active="true"] #session-main))
    assert has_element?(view, "#entries-stream", "Artifacts root branch message")

    # 2. Simulate mobile user switching to "Conversations" tab (persisting active_pane_id: "conversations").
    view
    |> element(
      ~s(.wb-mobile-tabs button[phx-click="wb_focus_pane"][phx-value-pane_id="conversations"])
    )
    |> render_click()

    assert has_element?(view, "#session-workbench[data-active-pane=conversations]")

    # Tapping Branch #2 switches conversation AND focuses "chat" so mobile/tabbed views show the transcript!
    view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{artifacts.session_id}/conversations/#{branch_cid}"])
    )
    |> render_click()

    assert_patched(view, ~p"/sessions/#{artifacts.session_id}/conversations/#{branch_cid}")
    assert has_element?(view, "#session-workbench[data-active-pane=chat]")
    assert has_element?(view, "#entries-stream", "Artifacts second branch message")

    # 3. Simulate mobile user switching to "Conversations" again and tapping the ALREADY-ACTIVE branch:
    #    must still return focus to "chat" rather than leaving the user stuck on "conversations"!
    view
    |> element(
      ~s(.wb-mobile-tabs button[phx-click="wb_focus_pane"][phx-value-pane_id="conversations"])
    )
    |> render_click()

    assert has_element?(view, "#session-workbench[data-active-pane=conversations]")

    view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{artifacts.session_id}/conversations/#{branch_cid}"])
    )
    |> render_click()

    assert has_element?(view, "#session-workbench[data-active-pane=chat]")
    assert has_element?(view, ~s(#wb-pane-chat[data-active="true"] #session-main))

    # 4. Open Session tree pane (which focuses "session-tree") and click "Switch to #1":
    #    must switch back to branch #1 AND focus primary "chat"!
    view |> element("#session-tree-button") |> render_click()
    assert has_element?(view, "#session-workbench[data-active-pane=session-tree]")

    view
    |> element(~s(#session-tree-list a[href="/sessions/#{artifacts.session_id}/conversations/1"]))
    |> render_click()

    assert_patched(view, ~p"/sessions/#{artifacts.session_id}/conversations/1")
    assert has_element?(view, "#session-workbench[data-active-pane=chat]")
    assert has_element?(view, "#entries-stream", "Artifacts root branch message")

    # 5. Navigate to peer via mobile "Sessions" ("inbox") tab, then back to "artifacts":
    #    neither session stays poisoned on "inbox"!
    view
    |> element(~s(.wb-mobile-tabs button[phx-click="wb_focus_pane"][phx-value-pane_id="inbox"]))
    |> render_click()

    assert has_element?(view, "#session-workbench[data-active-pane=inbox]")

    {:ok, peer_view, _} =
      view
      |> element(~s(#session-sidebar-inbox-tree a[data-session-id="#{peer.session_id}"]))
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(peer_view, "#session-workbench[data-active-pane=chat]")

    peer_view
    |> element(~s(.wb-mobile-tabs button[phx-click="wb_focus_pane"][phx-value-pane_id="inbox"]))
    |> render_click()

    {:ok, returned_view, _} =
      peer_view
      |> element(~s(#session-sidebar-inbox-tree a[data-session-id="#{artifacts.session_id}"]))
      |> render_click()
      |> follow_redirect(conn)

    assert has_element?(returned_view, "#session-workbench[data-active-pane=chat]")
    assert has_element?(returned_view, ~s(#wb-pane-chat[data-active="true"] #session-main))
  end

  test "embedded secondary chat panes wrap live_render in flex container and route subsession/tree navigation inside the workbench, and pre-0.13 daemon attach preserves local workspace layout",
       ctx do
    {:ok, %{session: parent_sess}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "parent-desk"}, ctx.daemon_opts)

    {:ok, %{session: sec_sess}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "secondary-desk"}, ctx.daemon_opts)

    {:ok, %{session: child_sess}} =
      Daemon.create_session(
        %{
          cwd: ctx.projects_dir,
          title: "child-worker",
          parent: %{session_id: sec_sess.session_id, conversation_id: 1}
        },
        ctx.daemon_opts
      )

    assert {:ok, _} =
             Daemon.execute_command(
               sec_sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-sec-b1",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Secondary branch 1"}
               },
               ctx.daemon_opts
             )

    {:ok, %{items: [sec_entry]}} =
      Daemon.scan_entries(sec_sess.session_id, 1, %{}, ctx.daemon_opts)

    assert {:ok, %{conversation_id: sec_b2}} =
             Daemon.execute_command(
               sec_sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "fork-sec-b2",
                 "conversation_id" => 1,
                 "command" => "fork",
                 "args" => %{"at_entry_id" => sec_entry.id}
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               sec_sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-sec-b2",
                 "conversation_id" => sec_b2,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Secondary branch 2"}
               },
               ctx.daemon_opts
             )

    prev_backend = Application.get_env(:harness_web, :backend)
    Application.put_env(:harness_web, :backend, LegacyPre013Backend)

    on_exit(fn ->
      if is_nil(prev_backend),
        do: Application.delete_env(:harness_web, :backend),
        else: Application.put_env(:harness_web, :backend, prev_backend)
    end)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{parent_sess.session_id}")

    # Open secondary session as a tab while attached to a pre-0.13 daemon (snapshots lack docs["workspace"]).
    view
    |> element(
      ~s(#session-sidebar-inbox-tree button[phx-click="wb_open_session_pane"][phx-value-session_id="#{sec_sess.session_id}"][phx-value-position="tab"])
    )
    |> render_click()

    sec_pane_id = "chat:#{sec_sess.session_id}:#{sec_b2}"
    sec_dom_id = "wb-chat-live-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    sec_prefix = "emb-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    assert has_element?(view, ".wb-embedded-session-wrap[data-chat-pane=\"#{sec_pane_id}\"]")

    sec_child = find_live_child(view, sec_dom_id)
    assert sec_child != nil
    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Secondary branch 2")

    # Open /tree inside the embedded chat pane -> opens the real workbench session_tree pane!
    # Clicking "Switch to #1" switches in-place without hijacking the parent URL!
    sec_child
    |> form("##{sec_prefix}composer-form", %{content: "/tree"})
    |> render_submit()

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-session-tree[data-pane-kind=session_tree]")

    view
    |> element(~s(#session-tree-list a[href="/sessions/#{sec_sess.session_id}/conversations/1"]))
    |> render_click()

    _ = :sys.get_state(sec_child.pid)
    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Secondary branch 1")

    # Trigger open_embedded_session from the embedded pane -> opens child_sess in parent workbench!
    render_hook(sec_child, "open_embedded_session", %{
      "sid" => child_sess.session_id,
      "cid" => "1"
    })

    child_pane_id = "chat:#{child_sess.session_id}"

    _ = :sys.get_state(view.pid)
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="#{child_pane_id}"]))

    # Committing a message on the first chat session (whose pre-0.13 snapshot/commit lacks "workspace")
    # preserves the local workbench tabs instead of resetting to WorkspaceLayout.default()!
    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    main_chat = chat_child(view)

    assert {:ok, _} =
             Daemon.execute_command(
               parent_sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "parent-commit-under-legacy-daemon",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Parent note"}
               },
               ctx.daemon_opts
             )

    _ = :sys.get_state(main_chat.pid)
    _ = :sys.get_state(view.pid)
    assert has_element?(main_chat, "#entries-stream", "Parent note")
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="#{sec_pane_id}"]))
    assert has_element?(view, ~s(.wb-tab[data-tab-pane-id="#{child_pane_id}"]))
  end

  test "switching branches from Conversations updates chat contents for secondary embedded chat panes and stale url_conversation_id routes",
       ctx do
    {:ok, %{session: sess_a}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "diy-dropbox"}, ctx.daemon_opts)

    {:ok, %{session: sess_b}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "diy-harness"}, ctx.daemon_opts)

    submit_note = fn sid, cid, req_id, text ->
      assert {:ok, _} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => req_id,
                   "conversation_id" => cid,
                   "command" => "submit",
                   "args" => %{"type" => "write", "content" => text}
                 },
                 ctx.daemon_opts
               )
    end

    fork_branch = fn sid, entry_id, req_id ->
      {:ok, %{conversation_id: new_cid}} =
        Daemon.execute_command(
          sid,
          %{
            "version" => 1,
            "request_id" => req_id,
            "conversation_id" => 1,
            "command" => "fork",
            "args" => %{"at_entry_id" => entry_id}
          },
          ctx.daemon_opts
        )

      new_cid
    end

    submit_note.(sess_a.session_id, 1, "seed-a1", "Dropbox root note")
    {:ok, %{items: [a_entry]}} = Daemon.scan_entries(sess_a.session_id, 1, %{}, ctx.daemon_opts)
    a_b2 = fork_branch.(sess_a.session_id, a_entry.id, "fork-a2")
    submit_note.(sess_a.session_id, a_b2, "seed-a2", "Dropbox branch two note")

    submit_note.(sess_b.session_id, 1, "seed-b1", "Harness root note")
    {:ok, %{items: [b_entry]}} = Daemon.scan_entries(sess_b.session_id, 1, %{}, ctx.daemon_opts)
    b_b2 = fork_branch.(sess_b.session_id, b_entry.id, "fork-b2")
    submit_note.(sess_b.session_id, b_b2, "seed-b2", "Harness branch two note")

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # Start on sess_a branch #1 (url_conversation_id == "1"), then open sess_b side by side.
    {:ok, view, _} =
      live(conn, ~p"/sessions/#{sess_a.session_id}/conversations/1?wb=multi-branch")

    view
    |> element(
      ~s(#session-sidebar-inbox-tree button[phx-click="wb_open_session_pane"][phx-value-session_id="#{sess_b.session_id}"][phx-value-position="right"])
    )
    |> render_click()

    sec_pane_id = "chat:#{sess_b.session_id}:#{b_b2}"
    sec_dom_id = "wb-chat-live-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    sec_prefix = "emb-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    sec_child = find_live_child(view, sec_dom_id)
    assert sec_child != nil
    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Harness branch two note")

    # Click branch #1 of sess_b in Conversations: BOTH pane title AND embedded chat contents must switch!
    view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{sess_b.session_id}/conversations/1"])
    )
    |> render_click()

    assert_patched(view, ~p"/sessions/#{sess_b.session_id}/conversations/1")
    _ = :sys.get_state(sec_child.pid)

    assert has_element?(
             view,
             ~s(.wb-tab.is-active[data-tab-pane-id="#{sec_pane_id}"] .wb-tab-title),
             "Chat"
           )

    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Harness root note")
    refute has_element?(sec_child, "##{sec_prefix}entries-stream", "Harness branch two note")

    assert has_element?(
             sec_child,
             ~s(##{sec_prefix}composer-form input[name="destination"][value="#{sess_b.session_id}:1"])
           )

    # Switch back to branch #b_b2 from Conversations: embedded chat contents switch back too!
    view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{sess_b.session_id}/conversations/#{b_b2}"])
    )
    |> render_click()

    assert_patched(view, ~p"/sessions/#{sess_b.session_id}/conversations/#{b_b2}")
    _ = :sys.get_state(sec_child.pid)

    assert has_element?(
             view,
             ~s(.wb-tab.is-active[data-tab-pane-id="#{sec_pane_id}"] .wb-tab-title),
             "##{b_b2}"
           )

    assert has_element?(sec_child, "##{sec_prefix}entries-stream", "Harness branch two note")

    # Also verify stale url_conversation_id case: mount /conversations/1, switch active context via
    # focusing another pane on branch #a_b2 without changing URL, then click branch #1 in Conversations!
    {:ok, stale_url_view, _} =
      live(conn, ~p"/sessions/#{sess_a.session_id}/conversations/1?wb=stale-url-cid")

    stale_url_view
    |> element(
      ~s(#branches-list .wb-row-quick-actions button[phx-click="wb_open_session_pane"][phx-value-conversation_id="#{a_b2}"][phx-value-position="tab"])
    )
    |> render_click()

    # Now active conversation is a_b2 while url_conversation_id is still "1".
    # Clicking branch #1 in Conversations must switch back to branch #1 rather than no-oping!
    stale_url_view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{sess_a.session_id}/conversations/1"])
    )
    |> render_click()

    assert has_element?(
             stale_url_view,
             ~s(#session-workbench[data-active-conversation-id="1"])
           )

    assert has_element?(stale_url_view, "#wb-pane-chat #entries-stream", "Dropbox root note")

    refute has_element?(
             stale_url_view,
             "#wb-pane-chat #entries-stream",
             "Dropbox branch two note"
           )
  end

  test "switching branches from Conversations updates only the focused pane when multiple branches of the same session or standalone chat:<sid> panes are open",
       ctx do
    {:ok, %{session: sess}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "same-session"}, ctx.daemon_opts)

    submit_note = fn cid, req_id, text ->
      assert {:ok, _} =
               Daemon.execute_command(
                 sess.session_id,
                 %{
                   "version" => 1,
                   "request_id" => req_id,
                   "conversation_id" => cid,
                   "command" => "submit",
                   "args" => %{"type" => "write", "content" => text}
                 },
                 ctx.daemon_opts
               )
    end

    submit_note.(1, "same-b1", "Same-session branch 1")
    {:ok, %{items: [root_entry]}} = Daemon.scan_entries(sess.session_id, 1, %{}, ctx.daemon_opts)

    {:ok, %{conversation_id: c2}} =
      Daemon.execute_command(
        sess.session_id,
        %{
          "version" => 1,
          "request_id" => "fork-c2",
          "conversation_id" => 1,
          "command" => "fork",
          "args" => %{"at_entry_id" => root_entry.id}
        },
        ctx.daemon_opts
      )

    submit_note.(c2, "same-b2", "Same-session branch 2")

    {:ok, %{conversation_id: c3}} =
      Daemon.execute_command(
        sess.session_id,
        %{
          "version" => 1,
          "request_id" => "fork-c3",
          "conversation_id" => 1,
          "command" => "fork",
          "args" => %{"at_entry_id" => root_entry.id}
        },
        ctx.daemon_opts
      )

    submit_note.(c3, "same-b3", "Same-session branch 3")

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # Part A: Single open chat pane with non-"chat" pane_id ("chat:<sid>:<cid>") opened from "/" workbench
    {:ok, solo_view, _} = live(conn, ~p"/?wb=solo-non-primary")
    render_hook(solo_view, "wb_open_pane", %{"kind" => "conversations", "position" => "right"})

    render_hook(solo_view, "wb_open_pane", %{
      "kind" => "chat",
      "position" => "left",
      "params" => %{"session_id" => sess.session_id, "conversation_id" => to_string(c2)}
    })

    solo_pane_id = "chat:#{sess.session_id}:#{c2}"
    solo_dom_id = "wb-chat-live-" <> String.replace(solo_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    solo_prefix = "emb-" <> String.replace(solo_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    solo_child = find_live_child(solo_view, solo_dom_id)
    assert solo_child != nil
    assert has_element?(solo_child, "##{solo_prefix}entries-stream", "Same-session branch 2")

    solo_view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{sess.session_id}/conversations/1"])
    )
    |> render_click()

    _ = :sys.get_state(solo_child.pid)
    assert has_element?(solo_child, "##{solo_prefix}entries-stream", "Same-session branch 1")
    refute has_element?(solo_child, "##{solo_prefix}entries-stream", "Same-session branch 2")

    # Even though solo_pane_id is named "chat:<sid>:<c2>" (now showing branch #1),
    # clicking "Open branch #c2 side by side" opens a second side-by-side chat pane
    # instead of clobbering solo_pane_id!
    solo_view
    |> element(
      ~s(#branches-list .wb-row-quick-actions button[phx-click="wb_open_session_pane"][phx-value-conversation_id="#{c2}"][phx-value-position="right"])
    )
    |> render_click()

    second_solo_id = "#{solo_pane_id}:2"

    second_solo_dom_id =
      "wb-chat-live-" <> String.replace(second_solo_id, ~r/[^a-zA-Z0-9_-]/, "-")

    second_solo_prefix = "emb-" <> String.replace(second_solo_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    second_solo_child = find_live_child(solo_view, second_solo_dom_id)
    assert second_solo_child != nil
    assert has_element?(solo_child, "##{solo_prefix}entries-stream", "Same-session branch 1")

    assert has_element?(
             second_solo_child,
             "##{second_solo_prefix}entries-stream",
             "Same-session branch 2"
           )

    # Part B: Two chat panes open side-by-side on different branches (#1 left "chat", #c2 right & focused).
    # Switching to #c3 from Conversations retargets the focused right pane without clobbering the left #1 pane!
    {:ok, split_view, _} =
      live(conn, ~p"/sessions/#{sess.session_id}/conversations/1?wb=same-sess-split")

    render_hook(split_view, "wb_reset_layout", %{})

    split_view
    |> element(
      ~s(#branches-list .wb-row-quick-actions button[phx-click="wb_open_session_pane"][phx-value-conversation_id="#{c2}"][phx-value-position="right"])
    )
    |> render_click()

    right_pane_id = "chat:#{sess.session_id}:#{c2}"
    right_dom_id = "wb-chat-live-" <> String.replace(right_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    right_prefix = "emb-" <> String.replace(right_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    # Both left ("chat") and right ("chat:...") panes are uniform EmbeddedSessionLive peers!
    left_child = chat_child(split_view, "chat")
    right_child = find_live_child(split_view, right_dom_id)
    assert left_child != nil
    assert right_child != nil
    assert has_element?(left_child, "#entries-stream", "Same-session branch 1")
    assert has_element?(right_child, "##{right_prefix}entries-stream", "Same-session branch 2")

    split_view
    |> element(
      ~s(#branches-list a.branch-link[href="/sessions/#{sess.session_id}/conversations/#{c3}"])
    )
    |> render_click()

    assert_patched(split_view, ~p"/sessions/#{sess.session_id}/conversations/#{c3}")
    _ = :sys.get_state(right_child.pid)
    _ = :sys.get_state(left_child.pid)

    assert has_element?(
             split_view,
             ~s(.wb-tab.is-active[data-tab-pane-id="#{right_pane_id}"] .wb-tab-title),
             "##{c3}"
           )

    assert has_element?(right_child, "##{right_prefix}entries-stream", "Same-session branch 3")
    refute has_element?(right_child, "##{right_prefix}entries-stream", "Same-session branch 2")

    # Left "chat" peer stayed on branch #1 with the exact same PID undisturbed!
    assert chat_child(split_view, "chat").pid == left_child.pid

    assert has_element?(
             split_view,
             ~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-title),
             "Chat"
           )

    assert has_element?(left_child, "#entries-stream", "Same-session branch 1")
    refute has_element?(left_child, "#entries-stream", "Same-session branch 3")
  end

  test "top app-bar session title toggle retargets running-context-pane across active tabs and embedded chat panes",
       ctx do
    {:ok, %{session: sess_a}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "alpha-context"}, ctx.daemon_opts)

    {:ok, %{session: sess_b}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "beta-context"}, ctx.daemon_opts)

    assert {:ok, _} =
             Daemon.execute_command(
               sess_a.session_id,
               %{
                 "version" => 1,
                 "request_id" => "ask-a",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Alpha current ask"}
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               sess_b.session_id,
               %{
                 "version" => 1,
                 "request_id" => "ask-b",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Beta current ask"}
               },
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sess_a.session_id}/conversations/1?wb=ctx-toggle")
    render_hook(view, "wb_reset_layout", %{})

    # 1. Primary "chat" tab active -> title button targets "#running-context-pane".
    assert has_element?(
             view,
             ~s(#app-bar-title-toggle[aria-controls="running-context-pane"][phx-click*="#running-context-pane"]),
             "alpha-context"
           )

    assert has_element?(view, "#running-context-pane", "Alpha current ask")

    # 2. Open sess_b as a second chat tab -> title button retargets to embedded "#emb-...-running-context-pane"!
    view
    |> element(
      ~s(#session-sidebar-inbox-tree button[phx-click="wb_open_session_pane"][phx-value-session_id="#{sess_b.session_id}"][phx-value-position="tab"])
    )
    |> render_click()

    sec_pane_id = "chat:#{sess_b.session_id}"
    safe_sec = String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-")
    sec_ctx_dom_id = "emb-#{safe_sec}-running-context-pane"
    sec_child = find_live_child(view, "wb-chat-live-#{safe_sec}")
    assert sec_child != nil

    assert has_element?(
             view,
             ~s(#app-bar-title-toggle[aria-controls="#{sec_ctx_dom_id}"][phx-click*="##{sec_ctx_dom_id}"]),
             "beta-context"
           )

    assert has_element?(sec_child, "##{sec_ctx_dom_id}", "Beta current ask")

    # 3. Focusing a contextual pane ("conversations") while secondary chat tab remains the visible chat tab
    #    preserves the embedded running-context-pane target.
    render_hook(view, "wb_focus_pane", %{"pane_id" => "conversations"})

    assert has_element?(
             view,
             ~s(#app-bar-title-toggle[aria-controls="#{sec_ctx_dom_id}"][phx-click*="##{sec_ctx_dom_id}"]),
             "beta-context"
           )

    # 4. Switching back to primary "chat" tab restores "#running-context-pane" as the toggle target!
    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()

    assert has_element?(
             view,
             ~s(#app-bar-title-toggle[aria-controls="running-context-pane"][phx-click*="#running-context-pane"]),
             "alpha-context"
           )
  end

  test "Files pane (FileBrowserComponent) finishes async root directory loading under HWeb.Backend.HTTP instead of staying stuck on Loading files",
       ctx do
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, _} = Application.ensure_all_started(:req)

    File.mkdir_p!(Path.join(ctx.projects_dir, "lib"))
    File.write!(Path.join(ctx.projects_dir, "README.md"), "# HTTP Files Pane\n")
    File.write!(Path.join([ctx.projects_dir, "lib", "demo.ex"]), "defmodule Demo, do: nil\n")

    {:ok, %{session: sess}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "http-files-sess"}, ctx.daemon_opts)

    if is_nil(Process.whereis(HWeb.TaskSupervisor)) do
      start_supervised!({Task.Supervisor, name: HWeb.TaskSupervisor})
    end

    if is_nil(Process.whereis(HWeb.Backend.Finch)) do
      start_supervised!({Finch, name: HWeb.Backend.Finch, pools: %{default: [size: 8, count: 1]}})
    end

    sse_reg = :"HWeb.Test.HTTP.SSEReg.#{System.unique_integer([:positive])}"
    sse_sup = :"HWeb.Test.HTTP.SSESup.#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :unique, name: sse_reg})
    start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: sse_sup})

    router_opts = [
      auth_server: ctx.daemon_opts[:auth_server],
      auth_table: ctx.daemon_opts[:auth_table],
      daemon: Daemon,
      daemon_opts: ctx.daemon_opts,
      sse_keepalive_ms: 100
    ]

    bandit =
      start_supervised!(
        {Bandit,
         plug: {H.HTTP.Router, router_opts},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    daemon_url = "http://127.0.0.1:#{port}"

    prev_backend = Application.get_env(:harness_web, :backend)
    prev_http = Application.get_env(:harness_web, :http_backend)

    Application.put_env(:harness_web, :backend, HWeb.Backend.HTTP)

    Application.put_env(:harness_web, :http_backend,
      daemon_url: daemon_url,
      token: ctx.owner_token,
      sse_sup: sse_sup,
      sse_registry: sse_reg
    )

    on_exit(fn ->
      if is_nil(prev_backend),
        do: Application.delete_env(:harness_web, :backend),
        else: Application.put_env(:harness_web, :backend, prev_backend)

      if is_nil(prev_http),
        do: Application.delete_env(:harness_web, :http_backend),
        else: Application.put_env(:harness_web, :http_backend, prev_http)
    end)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sess.session_id}?wb=http-files-wb")

    render_hook(view, "wb_open_pane", %{"kind" => "file_browser", "position" => "left"})

    # Synchronize deterministically on supervised tasks without Process.sleep/1.
    for child <- Task.Supervisor.children(HWeb.TaskSupervisor) do
      ref = Process.monitor(child)
      assert_receive {:DOWN, ^ref, :process, ^child, _reason}, 2_000
    end

    _ = :sys.get_state(view.pid)

    refute has_element?(view, "#wb-fb-files-files", "Loading files…")
    assert has_element?(view, "#wb-fb-files-files", "README.md")
    assert has_element?(view, "#wb-fb-files-files", "lib")
  end

  test "all chat panes are uniform EmbeddedSessionLive peers whose PIDs and DOM stay mounted across focus transitions",
       ctx do
    {:ok, %{session: sess_a}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "alpha-main"}, ctx.daemon_opts)

    {:ok, %{session: sess_b}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "beta-side"}, ctx.daemon_opts)

    assert {:ok, _} =
             Daemon.execute_command(
               sess_a.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-alpha",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Alpha initial message"}
               },
               ctx.daemon_opts
             )

    assert {:ok, _} =
             Daemon.execute_command(
               sess_b.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-beta",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Beta initial message"}
               },
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sess_a.session_id}/conversations/1?wb=no-flash-2s")
    render_hook(view, "wb_reset_layout", %{})

    alpha_child = chat_child(view, "chat")
    assert alpha_child != nil
    alpha_pid = alpha_child.pid

    # Type an unsent draft in "chat" (sess_a).
    alpha_child |> form("#composer-form", %{"content" => "Alpha unsent draft"}) |> render_change()
    assert has_element?(alpha_child, "#prompt-input", "Alpha unsent draft")
    assert has_element?(alpha_child, "#entries-stream", "Alpha initial message")

    # Open sess_b side-by-side (which immediately focuses sess_b's pane).
    view
    |> element(
      ~s(#session-sidebar-inbox-tree button[phx-click="wb_open_session_pane"][phx-value-session_id="#{sess_b.session_id}"][phx-value-position="right"])
    )
    |> render_click()

    sec_pane_id = "chat:#{sess_b.session_id}"
    sec_prefix = "emb-" <> String.replace(sec_pane_id, ~r/[^a-zA-Z0-9_-]/, "-") <> "-"

    beta_child = chat_child(view, sec_pane_id)
    assert beta_child != nil
    beta_pid = beta_child.pid
    assert has_element?(beta_child, "##{sec_prefix}entries-stream", "Beta initial message")

    # CRITICAL: "chat" peer process was NEVER unmounted, restarted, or swapped!
    assert chat_child(view, "chat").pid == alpha_pid
    assert Process.alive?(alpha_pid)
    assert has_element?(alpha_child, "#entries-stream", "Alpha initial message")
    assert has_element?(alpha_child, "#prompt-input", "Alpha unsent draft")

    # Meanwhile, WorkbenchLive's top app bar and contextual panes track focused sess_b ("beta-side").
    assert has_element?(view, "#session-app-bar .app-bar-title", "beta-side")

    assert has_element?(
             view,
             ~s(#session-workbench[data-active-session-id="#{sess_b.session_id}"])
           )

    # Live commits arriving on unfocused sess_a stream directly into alpha_child in real time!
    assert {:ok, _} =
             Daemon.execute_command(
               sess_a.session_id,
               %{
                 "version" => 1,
                 "request_id" => "bg-alpha",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Alpha background live update"}
               },
               ctx.daemon_opts
             )

    _ = :sys.get_state(alpha_child.pid)
    assert has_element?(alpha_child, "#entries-stream", "Alpha background live update")

    # Live commits arriving on focused sess_b update BOTH beta_child AND WorkbenchLive contextual chrome!
    assert {:ok, _} =
             Daemon.execute_command(
               sess_b.session_id,
               %{
                 "version" => 1,
                 "request_id" => "fg-beta",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Beta active context update"}
               },
               ctx.daemon_opts
             )

    _ = :sys.get_state(beta_child.pid)
    _ = :sys.get_state(view.pid)

    assert has_element?(beta_child, "##{sec_prefix}entries-stream", "Beta active context update")
    assert has_element?(view, "#app-bar-title-toggle", "beta-side")

    # Switching focus back and forth between the two chat panes keeps BOTH peer PIDs alive and untouched!
    render_hook(view, "wb_focus_pane", %{"pane_id" => "chat"})
    assert chat_child(view, "chat").pid == alpha_pid
    assert chat_child(view, sec_pane_id).pid == beta_pid
    assert has_element?(view, "#session-app-bar .app-bar-title", "alpha-main")
    assert has_element?(alpha_child, "#prompt-input", "Alpha unsent draft")

    render_hook(view, "wb_focus_pane", %{"pane_id" => sec_pane_id})
    assert chat_child(view, "chat").pid == alpha_pid
    assert chat_child(view, sec_pane_id).pid == beta_pid
    assert has_element?(view, "#session-app-bar .app-bar-title", "beta-side")
    assert has_element?(alpha_child, "#prompt-input", "Alpha unsent draft")

    # Contextual sidebar tag mutation while sess_b is focused edits sess_b (not sess_a),
    # while submitting alpha_child's composer sends directly to sess_a!
    render_hook(view, "add_session_tags", %{"tags" => "focused-beta"})

    assert {:ok, %{session: %{tags: ["focused-beta"]}}} =
             Daemon.get_session_detail(sess_b.session_id, ctx.daemon_opts)

    assert {:ok, %{session: %{tags: []}}} =
             Daemon.get_session_detail(sess_a.session_id, ctx.daemon_opts)

    alpha_child
    |> form("#composer-form", %{"content" => "/name alpha-renamed"})
    |> render_submit()

    assert {:ok, %{session: %{title: "alpha-renamed"}}} =
             Daemon.get_session_detail(sess_a.session_id, ctx.daemon_opts)

    assert {:ok, %{session: %{title: "beta-side"}}} =
             Daemon.get_session_detail(sess_b.session_id, ctx.daemon_opts)

    # Freshly mounting at /?wb=no-flash-2s mounts both peer chat panes cleanly with sess_b active!
    {:ok, remounted, _} = live(conn, ~p"/?wb=no-flash-2s")
    remounted_alpha = chat_child(remounted, "chat")
    remounted_beta = chat_child(remounted, sec_pane_id)
    assert remounted_alpha != nil
    assert remounted_beta != nil
    assert has_element?(remounted, "#session-app-bar .app-bar-title", "beta-side")
    assert has_element?(remounted_alpha, "#entries-stream", "Alpha background live update")
  end

  defp await_commit_containing(substring) when is_binary(substring) do
    assert_receive {:commit_frame, _seq, json}, 2_000

    if not String.contains?(json, substring) do
      await_commit_containing(substring)
    end
  end
end
