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

  test "opens file browser, file preview, sidebar, and extension panes dynamically and persists tiling/floating across reload",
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

    # Default single-pane chat is clean without redundant header chrome.
    assert has_element?(view, "#session-workbench[data-multi-pane=false]")
    assert has_element?(view, "#session-layout-button[popovertarget=session-layout-menu]")
    assert has_element?(view, "#wb-add-ext-acme-board-board", "Task Board")

    # Open file browser pane via Layout menu.
    view |> element("#wb-add-files-pane") |> render_click()
    assert has_element?(view, "#session-workbench[data-multi-pane=true]")
    assert has_element?(view, "#wb-pane-files[data-pane-kind=file_browser]")
    assert has_element?(view, ~s(#wb-pane-files button[phx-value-path="notes.md"]))

    # Clicking a file inside FileBrowserComponent opens/updates the file_preview pane next to chat.
    view
    |> element(~s(#wb-pane-files button[phx-click="review_open"][phx-value-path="notes.md"]))
    |> render_click()

    wait_until(fn ->
      has_element?(view, ~s(#wb-pane-preview[data-pane-kind=file_preview])) and
        has_element?(view, ~s(#session-file-review[data-review-file="notes.md"]))
    end)

    # Open sidebar as a dynamic pane (hides duplicate drawer, keeps #session-details single).
    view |> element("#wb-add-sidebar-pane") |> render_click()
    assert has_element?(view, "#wb-pane-sidebar[data-pane-kind=sidebar]")
    assert has_element?(view, "#wb-pane-sidebar aside#session-details:not([hidden])")
    assert has_element?(view, "#session-details-button[hidden]")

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

    # Dock floating pane back into tiled tree and close a pane.
    render_hook(reloaded, "wb_dock_pane", %{"pane_id" => "preview", "side" => "right"})
    refute has_element?(reloaded, "#wb-float-preview")
    assert has_element?(reloaded, "#wb-pane-preview[data-pane-kind=file_preview]")

    render_hook(reloaded, "wb_close_pane", %{"pane_id" => "sidebar"})
    refute has_element?(reloaded, "#wb-pane-sidebar")
    assert has_element?(reloaded, "aside#session-details[hidden]")
  end

  test "live workspace commands and H.Tools.Workspace update connected SessionLive over PubSub without reload",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "XYZ.md"), "# XYZ Spec\n\nSynced live.\n")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")
    refute has_element?(view, "#wb-pane-preview")

    # External workspace command (as from another client or coordinator).
    assert {:ok, _receipt} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "open-xyz-cmd",
                 "conversation_id" => 1,
                 "command" => "workspace",
                 "args" => %{
                   "action" => "open_pane",
                   "kind" => "file_preview",
                   "params" => %{"path" => "XYZ.md"}
                 }
               },
               ctx.daemon_opts
             )

    wait_until(fn ->
      has_element?(view, "#wb-pane-preview[data-pane-kind=file_preview]") and
        has_element?(view, ~s(#session-file-review[data-review-file="XYZ.md"]))
    end)

    # Also verify H.Tools.Workspace execution from a model tool call updates the live DOM.
    File.write!(Path.join(ctx.projects_dir, "ABC.md"), "# ABC Spec\n")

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

    view |> form("#composer-form", %{content: "Open ABC.md"}) |> render_submit()

    wait_until(fn ->
      has_element?(view, ~s(#session-file-review[data-review-file="ABC.md"]))
    end)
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

    # Delete the custom preset and verify default falls back to built-in default-chat.
    view |> element("#wb-preset-delete-my-coding-desk") |> render_click()
    refute has_element?(view, "#wb-preset-my-coding-desk")

    assert {:ok, %{default_preset_id: "default-chat"}} =
             WorkspacePresets.list_presets(ctx.daemon_opts)

    # Reset layout restores single-pane chat.
    view |> element("#wb-reset-layout") |> render_click()
    assert has_element?(view, "#session-workbench[data-multi-pane=false]")
    assert WorkspaceLayout.from_doc(nil)["preset_id"] == "default-chat"
  end

  test "exclusive browser tab (PaneLive) renders preview, files, sidebar, chat, and receives live updates",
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

    # Sidebar tab renders session details interactively.
    {:ok, sidebar_view, _} = live(conn, ~p"/sessions/#{sid}/panes/sidebar")
    assert has_element?(sidebar_view, "aside#session-details:not([hidden])")
    assert has_element?(sidebar_view, "#session-details .session-id-label", "id: #{sid}")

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

    wait_until(fn ->
      has_element?(chat_view, "#entries-stream", "Synced to exclusive chat tab")
    end)

    # Unauthenticated request to PaneLive redirects to /login.
    unauth_conn = get(build_conn(), "/sessions/#{sid}/panes/preview?path=notes.md")

    assert redirected_to(unauth_conn) ==
             HWeb.Auth.login_path("/sessions/#{sid}/panes/preview?path=notes.md")
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) < deadline do
        Process.sleep(15)
        do_wait_until(fun, deadline)
      else
        flunk("condition did not become true within timeout")
      end
    end
  end
end
