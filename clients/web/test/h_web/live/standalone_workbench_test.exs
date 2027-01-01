defmodule HWeb.StandaloneWorkbenchTest do
  use HWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias H.Daemon
  alias H.Provider.Fake

  test "mounts / directly into session-free workbench, transitions contextual panes across 0 chat panes and 0 total panes, and resumes on session open",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "README.md"), "# Workbench Readme\n")

    {:ok, %{session: sess}} =
      Daemon.create_session(
        %{cwd: ctx.projects_dir, title: "alpha-feature"},
        ctx.daemon_opts
      )

    assert {:ok, _} =
             Daemon.execute_command(
               sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-alpha",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Alpha session message"}
               },
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # 1. Mount "/" directly: opens standalone empty workbench (Workspaces + Sessions), zero chat panes.
    {:ok, view, _html} = live(conn, ~p"/?wb=tab-lifecycle")
    assert page_title(view) == "Workbench — H"
    assert has_element?(view, ~s(#session-workbench[data-workbench-id="tab-lifecycle"]))
    assert has_element?(view, "#session-workbench:not([data-active-session-id])")
    assert has_element?(view, "#session-app-bar .app-bar-title", "Workbench")
    refute has_element?(view, "#wb-active-context-indicator")

    assert has_element?(view, "#wb-pane-workspaces[data-pane-kind=workspaces]")
    assert has_element?(view, "#wb-pane-inbox[data-pane-kind=inbox]")
    refute has_element?(view, "[data-pane-kind=chat]")
    refute has_element?(view, "#session-actions-button")

    # 2. Open contextual panes while zero chat panes are open -> clean empty states.
    for kind <- ~w(sidebar conversations file_browser file_preview agent_settings session_tree) do
      render_hook(view, "wb_open_pane", %{"kind" => kind, "position" => "tab"})
      assert has_element?(view, ~s([data-contextual-empty="#{kind}"]))
    end

    # 3. Open the alpha-feature session as a chat pane from the Sessions pane ->
    #    active context indicator & contextual panes automatically populate!
    render_hook(view, "wb_open_session_pane", %{
      "session_id" => sess.session_id,
      "conversation_id" => "1",
      "position" => "left"
    })

    assert has_element?(
             view,
             ~s(#session-workbench[data-active-session-id="#{sess.session_id}"][data-active-conversation-id="1"])
           )

    assert has_element?(view, "#session-app-bar .app-bar-title", "alpha-feature")

    assert has_element?(view, "#wb-pane-chat #entries-stream", "Alpha session message")
    refute has_element?(view, ~s([data-contextual-empty="session_tree"]))

    # Activate sidebar tab -> shows live session details for alpha-feature!
    render_hook(view, "wb_focus_pane", %{"pane_id" => "sidebar"})
    refute has_element?(view, ~s([data-contextual-empty="sidebar"]))
    assert has_element?(view, "#session-details .session-id-label", "id: #{sess.session_id}")

    # 4. Close the ONLY chat pane -> allowed! Transitions back to zero chat panes & empty contextual state.
    render_hook(view, "wb_close_pane", %{"pane_id" => "chat"})
    refute has_element?(view, "[data-pane-kind=chat]")

    assert has_element?(view, "#session-workbench:not([data-active-session-id])")
    assert has_element?(view, "#session-app-bar .app-bar-title", "Workbench")

    assert has_element?(view, ~s([data-contextual-empty="sidebar"]))

    # 5. Also verify closing the last chat pane from /sessions/:sid patches URL to /workbench/:wb_id!
    {:ok, sess_view, _} = live(conn, ~p"/sessions/#{sess.session_id}?wb=tab-url-patch")
    render_hook(sess_view, "wb_reset_layout", %{})

    assert has_element?(
             sess_view,
             ~s(#session-workbench[data-active-session-id="#{sess.session_id}"])
           )

    for pane_id <- ~w(chat sidebar conversations inbox) do
      render_hook(sess_view, "wb_close_pane", %{"pane_id" => pane_id})
    end

    assert_patched(sess_view, ~p"/workbench/tab-url-patch")
    assert has_element?(sess_view, ~s(#session-workbench[data-pane-count="0"]))
    assert has_element?(sess_view, "#wb-empty-stage")

    # Recover from 0 open panes via empty-stage button!
    sess_view |> element("#wb-empty-open-workspaces") |> render_click()
    refute has_element?(sess_view, "#wb-empty-stage")
    assert has_element?(sess_view, "#wb-pane-workspaces[data-pane-kind=workspaces]")
  end

  test "supports multiple concurrent open workbench instances across browser tabs and routes H.Tools.Workspace to the matching tab",
       ctx do
    File.write!(Path.join(ctx.projects_dir, "tab_b_only.md"), "# Tab B File\n")

    {:ok, %{session: sess_a}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "tab-a-session"}, ctx.daemon_opts)

    {:ok, %{session: sess_b}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "tab-b-session"}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    {:ok, tab_a, _} = live(conn, ~p"/sessions/#{sess_a.session_id}?wb=tab-alpha")
    {:ok, tab_b, _} = live(conn, ~p"/sessions/#{sess_b.session_id}?wb=tab-beta")

    # Mutate Tab A layout (open file_browser, close sidebar) — Tab B remains untouched!
    render_hook(tab_a, "wb_open_pane", %{"kind" => "file_browser", "position" => "left"})
    render_hook(tab_a, "wb_close_pane", %{"pane_id" => "sidebar"})

    assert has_element?(tab_a, "#wb-pane-files[data-pane-kind=file_browser]")
    refute has_element?(tab_a, "#wb-pane-sidebar")

    refute has_element?(tab_b, "#wb-pane-files")
    assert has_element?(tab_b, "#wb-pane-sidebar[data-pane-kind=sidebar]")

    assert has_element?(
             tab_a,
             ~s(#session-workbench[data-active-session-id="#{sess_a.session_id}"])
           )

    assert has_element?(
             tab_b,
             ~s(#session-workbench[data-active-session-id="#{sess_b.session_id}"])
           )

    # Execute H.Tools.Workspace from sess_b -> updates Tab B live without touching Tab A!
    assert {:ok, _} =
             Daemon.subscribe_conversation(sess_b.session_id, 1, self(), nil, ctx.daemon_opts)

    Fake.push_step(
      ctx.fake,
      {:reply, [],
       %{
         content: [%{type: "text", text: "Opening tab_b_only.md"}],
         tool_calls: [
           %{
             id: "call-tab-b-ws",
             name: "workspace",
             arguments: %{
               "op" => "open_pane",
               "kind" => "file_preview",
               "path" => "tab_b_only.md"
             }
           }
         ],
         finish_reason: "tool_calls"
       }}
    )

    Fake.push_step(ctx.fake, {:reply, [], %{content: "Opened on Tab B."}})

    chat_child(tab_b)
    |> form("#composer-form", %{content: "Preview tab_b_only.md"})
    |> render_submit()

    await_commit_containing("Opened on Tab B.")
    _ = :sys.get_state(tab_b.pid)
    _ = :sys.get_state(tab_a.pid)

    assert has_element?(tab_b, ~s(#session-file-review[data-review-file="tab_b_only.md"]))
    refute has_element?(tab_a, "#wb-pane-preview")

    # workbench.json is persisted on disk and session conversation snapshots omit "workspace".
    assert File.regular?(Path.join(ctx.data_dir, "workbench.json"))

    assert {:ok, {:snapshot, _seq, snap_bin}} =
             Daemon.subscribe_conversation(sess_b.session_id, 1, self(), nil, ctx.daemon_opts)

    refute Map.has_key?(JSON.decode!(snap_bin)["docs"], "workspace")
  end

  test "preserves session-independent and chat single-pane browser tabs (PaneLive)", ctx do
    {:ok, %{session: sess}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "pane-tab-sess"}, ctx.daemon_opts)

    assert {:ok, _} =
             Daemon.execute_command(
               sess.session_id,
               %{
                 "version" => 1,
                 "request_id" => "seed-pane-chat",
                 "conversation_id" => 1,
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "Hello from exclusive chat pane"}
               },
               ctx.daemon_opts
             )

    conn = log_in_owner(ctx.conn, ctx.owner_token)

    # 1. Session-independent /panes/workspaces, /panes/inbox, /panes/settings, and contextual /panes/sidebar
    {:ok, ws_pane, _} = live(conn, ~p"/panes/workspaces?wb=pane-only-wb")
    assert has_element?(ws_pane, "#pane-exclusive[data-pane-id=workspaces]")
    assert has_element?(ws_pane, "#pane-session-link", "← Workbench")

    {:ok, inbox_pane, _} = live(conn, ~p"/panes/inbox?wb=pane-only-wb")
    assert has_element?(inbox_pane, "#pane-exclusive[data-pane-id=inbox]")
    assert has_element?(inbox_pane, ~s(#session-inbox-switcher[data-inbox-scope="all"]))
    assert has_element?(inbox_pane, ~s(a[data-session-id="#{sess.session_id}"]))

    {:ok, settings_pane, _} = live(conn, ~p"/panes/settings?wb=pane-only-wb")
    assert has_element?(settings_pane, "#pane-exclusive[data-pane-id=settings]")
    assert find_live_child(settings_pane, "wb-settings-live-settings") != nil

    {:ok, empty_sidebar, _} = live(conn, ~p"/panes/sidebar?wb=pane-only-wb")
    assert has_element?(empty_sidebar, ~s([data-contextual-empty="sidebar"]))

    # 2. Bind sess to workbench "chat-wb" and open /workbench/chat-wb/panes/chat -> renders live chat!
    assert {:ok, _} =
             Daemon.open_workbench(
               %{
                 "workbench_id" => "chat-wb",
                 "session_id" => sess.session_id,
                 "conversation_id" => "1"
               },
               ctx.daemon_opts
             )

    {:ok, wb_chat_pane, _} = live(conn, ~p"/workbench/chat-wb/panes/chat")

    assert has_element?(
             wb_chat_pane,
             "#session-main #entries-stream",
             "Hello from exclusive chat pane"
           )

    assert has_element?(wb_chat_pane, "#session-main #composer-form")
  end

  defp await_commit_containing(substring) when is_binary(substring) do
    assert_receive {:commit_frame, _seq, json}, 2_000

    if not String.contains?(json, substring) do
      await_commit_containing(substring)
    end
  end
end
