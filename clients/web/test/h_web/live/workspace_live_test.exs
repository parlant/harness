Code.require_file("../../../../../fixtures/workspace_scan_gate.exs", __DIR__)

defmodule HWeb.WorkspaceLiveTest do
  use HWeb.ConnCase, async: false

  alias H.{Catalog, Daemon}

  defp wait_for_session(view, session_id, attempts \\ 40) do
    listed? = has_element?(view, ~s(#folder-sessions-list a[data-session-id="#{session_id}"]))

    if not listed? and attempts > 0 do
      Process.sleep(25)
      wait_for_session(view, session_id, attempts - 1)
    else
      assert listed?
    end
  end

  test "browses folders and previews their sessions without changing the current directory",
       %{
         conn: conn,
         projects_dir: projects_dir,
         owner_token: owner_token,
         daemon_opts: daemon_opts
       } do
    repo_dir = Path.join(projects_dir, "alpha-app")
    File.mkdir_p!(Path.join(repo_dir, ".git"))
    File.write!(Path.join(repo_dir, "mix.exs"), "defmodule Alpha.MixProject, do: nil\n")
    File.write!(Path.join(repo_dir, "AGENTS.md"), "Keep tests fast.\n")

    nested_dir = Path.join(repo_dir, "nested")
    File.mkdir_p!(nested_dir)

    {:ok, %{session: current}} = Daemon.create_session(%{"cwd" => projects_dir}, daemon_opts)
    {:ok, %{session: existing}} = Daemon.create_session(%{"cwd" => repo_dir}, daemon_opts)
    {:ok, %{session: nested}} = Daemon.create_session(%{"cwd" => nested_dir}, daemon_opts)

    conn = log_in_owner(conn, owner_token)
    {:ok, view, _html} = live(conn, "/workspaces")
    html = render_async(view, 2_000)

    assert has_element?(view, "#workspace-sessions #all-sessions-list")
    assert has_element?(view, ".workspace-browser #directories-list")
    refute has_element?(view, "#ui-inspector")
    assert html =~ "Workspace Browser"
    assert html =~ "alpha-app/"
    assert html =~ ".git"
    assert html =~ "mix.exs"
    assert html =~ "AGENTS.md"
    assert html =~ "1 direct / 2 total"
    refute has_element?(view, "#start-session-form")

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{current.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{existing.session_id}"])
           )

    folder = ~s(button[phx-click="select_dir"][phx-value-path="#{repo_dir}"])
    view |> element(folder) |> render_click()

    assert has_element?(view, folder <> ~s([aria-pressed="true"]))
    assert has_element?(view, ~s(#workspace-path-input[value="#{projects_dir}"]))
    assert has_element?(view, ~s(.workspace-columns[data-pane="sessions"]))
    assert has_element?(view, "#workspace-sessions-path", repo_dir)

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{existing.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{current.session_id}"])
           )

    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="#{nested.session_id}"]))

    {:ok, %{session: live_session}} = Daemon.create_session(%{"cwd" => repo_dir}, daemon_opts)
    wait_for_session(view, live_session.session_id)

    view |> element(folder) |> render_click()
    assert has_element?(view, folder <> ~s([aria-pressed="false"]))

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{current.session_id}"])
           )

    view |> element(folder) |> render_click()
    view |> element(~s(button[phx-click="clear_dir_selection"])) |> render_click()

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{current.session_id}"])
           )

    view
    |> element(~s(button[phx-click="browse_dir"][phx-value-path="#{repo_dir}"]))
    |> render_click()

    render_async(view, 2_000)
    assert has_element?(view, ~s(#workspace-path-input[value="#{repo_dir}"]))
    assert has_element?(view, ~s(.workspace-columns[data-pane="folders"]))

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{existing.session_id}"])
           )
  end

  test "opens a new session dialog for the explicit directory before creating anything", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    repo_dir = Path.join(cwd, "alpha-app")
    File.mkdir_p!(repo_dir)

    conn = log_in_owner(conn, token)
    {:ok, view, _html} = live(conn, "/workspaces")
    render_async(view, 2_000)

    view
    |> element(~s(button[phx-click="select_dir"][phx-value-path="#{repo_dir}"]))
    |> render_click()

    view |> element("#new-current-session-btn") |> render_click()
    assert_push_event(view, "open_panel", %{id: "workspace-new-session"})
    assert has_element?(view, "#new-session-directory", cwd)
    refute has_element?(view, "#new-session-directory", repo_dir)
    assert {:ok, []} = Daemon.list_sessions(%{}, opts)

    view
    |> element(~s([popover] button[phx-click="prepare_session"][phx-value-cwd="#{repo_dir}"]))
    |> render_click()

    assert_push_event(view, "open_panel", %{id: "workspace-new-session"})
    assert has_element?(view, "#new-session-directory", repo_dir)
    assert {:ok, []} = Daemon.list_sessions(%{}, opts)

    view |> form("#start-session-form", %{session_id: "invalid/id"}) |> render_submit()
    assert has_element?(view, "#start-session-form [role=alert]")
    assert has_element?(view, ~s(#new-session-id-input[value="invalid/id"]))
    assert {:ok, []} = Daemon.list_sessions(%{}, opts)

    {:error, {:live_redirect, %{to: to_path}}} =
      view |> form("#start-session-form", %{session_id: ""}) |> render_submit()

    assert to_path =~ ~r"^/sessions/alpha-app-[0-9a-f]+$"
    sid = String.replace_prefix(to_path, "/sessions/", "")
    assert {:ok, %{session: %{cwd: ^repo_dir}}} = Daemon.get_session_detail(sid, opts)
    assert H.Provider.Fake.requests(ctx.fake) == []

    {:ok, session_view, _html} = live(conn, to_path)
    assert has_element?(session_view, "#reply[open]")
  end

  test "keeps the previous listing usable while an open waits and ignores late results", ctx do
    gated = Path.join(ctx.projects_dir, "gated")
    other = Path.join(ctx.projects_dir, "other")
    File.mkdir_p!(Path.join(gated, "pending-child"))
    File.mkdir_p!(Path.join(other, "available-child"))

    opts =
      Keyword.put(
        ctx.daemon_opts,
        :workspace_scanner,
        H.Test.WorkspaceScanGate.scanner(self(), gated, :open)
      )

    Application.put_env(:harness_web, :daemon_opts, opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/workspaces")
    assert render_async(view, 2_000) =~ "other/"

    render_click(view, "browse_dir", %{"path" => gated})
    assert_receive {:scan_gate, :open, worker}
    assert has_element?(view, "#workspace-scan-status")
    assert render(view) =~ "other/"
    refute render(view) =~ "pending-child/"

    render_click(view, "browse_dir", %{"path" => other})
    assert render_async(view, 2_000) =~ "available-child/"
    send(worker, :release_scan)
    assert_receive {:scan_closed, ^worker}
    refute render(view) =~ "pending-child/"
    assert has_element?(view, ~s(#workspace-path-input[value="#{other}"]))
  end

  test "workspace session pencil renames a live session", ctx do
    opts = ctx.daemon_opts
    {:ok, %{session: %{session_id: sid}}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)
    {:ok, view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/workspaces")
    render_async(view, 2_000)
    rename = ~s(#folder-sessions-list-actions-rename-#{sid})

    assert has_element?(
             view,
             ~s(button[popovertarget="folder-sessions-list-actions-rename-#{sid}"])
           )

    view |> form(rename <> " form", %{"title" => "Workspace title"}) |> render_submit()
    assert has_element?(view, ~s([data-session-row="#{sid}"] .inbox-row-name), "Workspace title")
    assert {:ok, %{title: "Workspace title"}} = Catalog.get_session(sid, opts[:catalog_table])
  end

  test "filters folder sessions by active, running, archived, and all and supports row actions",
       ctx do
    catalog = Keyword.fetch!(ctx.daemon_opts, :catalog)
    archived_sid = "archive-" <> String.duplicate("a", 60)

    assert {:ok, _} =
             Catalog.put_session(catalog, %{
               session_id: "ws-idle",
               cwd: ctx.projects_dir,
               title: "Idle active session",
               attention: "idle",
               needs_attention: true
             })

    assert {:ok, _} =
             Catalog.put_session(catalog, %{
               session_id: "ws-running",
               cwd: ctx.projects_dir,
               title: "Running active session",
               active: true,
               attention: "running",
               activity_kind: "tool",
               activity_label: "bash"
             })

    assert {:ok, _} =
             Catalog.put_session(catalog, %{
               session_id: archived_sid,
               cwd: ctx.projects_dir,
               title: "An archived session with a long ID",
               archived: true
             })

    {:ok, view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/workspaces")
    render_async(view, 2_000)

    # Defaults to active (unarchived) sessions only
    assert has_element?(view, "#workspace-folder-filter-inbox.is-active", "2")
    assert has_element?(view, "#workspace-folder-filter-running", "1")
    assert has_element?(view, "#workspace-folder-filter-archived", "1")
    assert has_element?(view, "#workspace-folder-filter-all", "3")

    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))
    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-running"]))
    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="#{archived_sid}"]))

    # Pencil naming and three-dot actions are separate, using unique IDs per row.
    assert has_element?(
             view,
             ~s(#folder-sessions-list [data-session-row="ws-idle"] button[popovertarget="folder-sessions-list-actions-rename-ws-idle"][aria-label="Rename session ws-idle"])
           )

    assert has_element?(
             view,
             ~s(#folder-sessions-list #folder-sessions-list-actions-rename-ws-idle form[phx-submit="rename_session"] input[name="title"])
           )

    # Three-dot actions menu is present with unique popover ID per session row
    assert has_element?(
             view,
             ~s(#folder-sessions-list [data-session-row="ws-idle"] button[popovertarget="folder-sessions-list-actions-ws-idle"])
           )

    assert has_element?(
             view,
             ~s(#folder-sessions-list #folder-sessions-list-actions-ws-idle button[phx-click="archive_session"])
           )

    # Switch to Running
    view |> element("#workspace-folder-filter-running") |> render_click()
    assert has_element?(view, "#workspace-folder-filter-running.is-active")
    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-running"]))
    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))
    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="#{archived_sid}"]))

    # Switch to Archived
    view |> element("#workspace-folder-filter-archived") |> render_click()
    assert has_element?(view, "#workspace-folder-filter-archived.is-active")

    assert has_element?(
             view,
             ~s(#folder-sessions-list a[data-session-id="#{archived_sid}"][href="/sessions/#{archived_sid}"])
           )

    assert has_element?(view, "#folder-sessions-list .inbox-archived-tag", "archived")
    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))

    # Switch to All
    view |> element("#workspace-folder-filter-all") |> render_click()
    assert has_element?(view, "#workspace-folder-filter-all.is-active")
    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))
    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-running"]))
    assert has_element?(view, ~s(#folder-sessions-list a[data-session-id="#{archived_sid}"]))

    # Archive from the three-dot menu and verify counts and active filter update
    view |> element("#workspace-folder-filter-inbox") |> render_click()

    view
    |> element(
      ~s(#folder-sessions-list [data-session-row="ws-idle"] button[phx-click="archive_session"])
    )
    |> render_click()

    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))
    assert has_element?(view, "#workspace-folder-filter-inbox", "1")
    assert has_element?(view, "#workspace-folder-filter-archived", "2")

    # Unarchive from Archived view restores it to Active
    view |> element("#workspace-folder-filter-archived") |> render_click()

    view
    |> element(
      ~s(#folder-sessions-list [data-session-row="ws-idle"] button[phx-click="unarchive_session"])
    )
    |> render_click()

    refute has_element?(view, ~s(#folder-sessions-list a[data-session-id="ws-idle"]))
    assert has_element?(view, "#workspace-folder-filter-inbox", "2")
    assert has_element?(view, "#workspace-folder-filter-archived", "1")
  end

  test "renders folders on initial HTTP response without blocking when fast", ctx do
    repo_dir = Path.join(ctx.projects_dir, "fast-repo")
    File.mkdir_p!(repo_dir)

    conn =
      ctx.conn
      |> log_in_owner(ctx.owner_token)
      |> get("/workspaces")

    body = html_response(conn, 200)
    assert body =~ "fast-repo/"
    assert body =~ ctx.projects_dir
  end

  test "keeps subsessions out of WorkspaceLive sidebar and attention counts", %{
    conn: conn,
    projects_dir: projects_dir,
    owner_token: owner_token,
    daemon_opts: daemon_opts
  } do
    catalog = Keyword.fetch!(daemon_opts, :catalog)
    repo_dir = Path.join(projects_dir, "root-repo") |> Path.expand()
    wt_dir = Path.join(projects_dir, "wt-sub") |> Path.expand()
    File.mkdir_p!(repo_dir)
    File.mkdir_p!(wt_dir)

    {:ok, _} =
      Catalog.put_session(catalog, %{
        session_id: "ws-root",
        cwd: repo_dir,
        title: "Root Session",
        active: true,
        attention: "running"
      })

    {:ok, _} =
      Catalog.put_session(catalog, %{
        session_id: "ws-child",
        cwd: wt_dir,
        title: "Hidden Subsession",
        attention: "idle",
        parent: %{session_id: "ws-root", conversation_id: 1, at_entry_id: 3, depth: 1},
        role: "subagent"
      })

    conn = log_in_owner(conn, owner_token)
    {:ok, view, _html} = live(conn, "/workspaces")

    assert has_element?(view, ~s(#all-sessions-list a[data-session-id="ws-root"]))
    refute has_element?(view, ~s(#all-sessions-list a[data-session-id="ws-child"]))
    refute has_element?(view, ~s(#workspace-inbox-link .badge))
  end
end
