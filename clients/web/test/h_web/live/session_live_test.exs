defmodule HWeb.SessionLiveTest do
  use HWeb.ConnCase, async: false

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake

  import Phoenix.LiveViewTest

  test "empty session composer changes harness without replacing the session or draft", ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)

    sid = session.session_id
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{sid}")
    chat = chat_child(view)

    chat |> form("#composer-form", %{"content" => "Unsent draft"}) |> render_change()
    assert has_element?(chat, "#prompt-input", "Unsent draft")

    chat
    |> element("#composer-harness-select")
    |> render_change(%{"harness_id" => "code_mode"})

    assert has_element?(chat, ~s(#composer-harness-select option[value="code_mode"][selected]))
    assert has_element?(chat, "#composer-harness-select.composer-harness-select")
    refute has_element?(chat, "#composer-harness-select.select")
    assert has_element?(chat, "#composer-actions .composer-attach + .composer-harness")
    assert has_element?(chat, "#prompt-input", "Unsent draft")

    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, ~s(#settings-harness-select option[value="code_mode"][selected]))
    refute has_element?(view, "#settings-harness-select[disabled]")

    view
    |> element("#settings-harness-select")
    |> render_change(%{"harness_id" => "coding"})

    assert has_element?(view, ~s(#settings-harness-select option[value="coding"][selected]))

    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    chat = chat_child(view)
    assert has_element?(chat, ~s(#composer-harness-select option[value="coding"][selected]))
    assert has_element?(chat, "#prompt-input", "Unsent draft")

    chat
    |> element("#composer-harness-select")
    |> render_change(%{"harness_id" => "code_mode"})

    _ = :sys.get_state(view.pid)
    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, ~s(#settings-harness-select option[value="code_mode"][selected]))

    assert {:ok, %{session: %{session_id: ^sid, harness_id: "code_mode"}}} =
             Daemon.get_session_detail(sid, ctx.daemon_opts)

    assert {:ok, _} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "first-message",
                 "conversation_id" => "1",
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "hello"}
               },
               ctx.daemon_opts
             )

    assert has_element?(view, "#settings-harness-select[disabled]")

    render_hook(view, "select_empty_harness", %{"harness_id" => "coding"})

    assert has_element?(view, "#settings-harness-select[disabled]")
    assert has_element?(view, ~s(#settings-harness-select option[value="code_mode"][selected]))

    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    chat = chat_child(view)
    refute has_element?(chat, "#composer-harness-select")

    assert has_element?(
             chat,
             "#composer-actions .composer-attach + .composer-harness-name",
             "Code Mode"
           )

    assert {:ok, %{session: %{harness_id: "code_mode"}}} =
             Daemon.get_session_detail(sid, ctx.daemon_opts)
  end

  test "conversation sidebar keeps long branch titles and fork provenance in separate truncation targets",
       ctx do
    opts = ctx.daemon_opts
    {:ok, %{session: %{session_id: sid}}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)

    assert {:ok, _} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "note-for-sidebar-fork",
                 "conversation_id" => "1",
                 "command" => "submit",
                 "args" => %{"type" => "write", "content" => "fork point"}
               },
               opts
             )

    assert {:ok, %{items: [note]}} = Daemon.scan_entries(sid, "1", %{}, opts)

    assert {:ok, %{conversation_id: fork}} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "sidebar-fork",
                 "conversation_id" => "1",
                 "command" => "fork",
                 "args" => %{"at_entry_id" => note.id}
               },
               opts
             )

    title = String.duplicate("Long branch name ", 9) |> String.trim()
    assert {:ok, _} = Daemon.triage_branch(sid, fork, %{"title" => title}, opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    assert has_element?(view, ~s(#branches-list .branch-link-name[title="#{title}"]), title)
    assert has_element?(view, "#branches-list .branch-link-id", "##{fork}")
    assert has_element?(view, "#branches-list .branch-link-origin", "from #1@##{note.id}")
  end

  test "branch controls update current and switcher rows without navigating", ctx do
    opts = ctx.daemon_opts
    {:ok, %{session: %{session_id: sid}}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}")

    menu = "#session-branch-actions-1"

    assert has_element?(
             view,
             ~s(#branches-list button[popovertarget="session-branch-actions-1"][aria-haspopup=menu])
           )

    rename = "#session-branch-rename-1"
    assert has_element?(view, menu <> "[popover][role=menu] a[role=menuitem]", "Files")
    refute has_element?(view, menu <> " input[name=title]")
    assert has_element?(view, ~s(#branches-list button[popovertarget="session-branch-rename-1"]))
    assert has_element?(view, rename <> "[popover] input[name=title]")
    view |> form(rename <> " form", %{"title" => "Review notes"}) |> render_submit()
    assert has_element?(view, "#branches-list .branch-link", "Review notes")

    session_rename = ~s(#session-sidebar-inbox-tree-actions-rename-#{sid})

    assert has_element?(
             view,
             ~s(button[popovertarget="session-sidebar-inbox-tree-actions-rename-#{sid}"][aria-label="Rename session #{sid}"])
           )

    assert has_element?(
             view,
             session_rename <> " form[phx-submit=rename_session] input[name=title]"
           )

    view |> form(session_rename <> " form", %{"title" => "Session title"}) |> render_submit()
    assert has_element?(view, ".app-bar h1", "Session title")
    assert has_element?(view, "#branches-list .branch-link", "Review notes")
    assert {:ok, %{session: %{title: "Session title"}}} = Daemon.get_session_detail(sid, opts)

    view |> element(menu <> " [phx-value-needs_attention=false]") |> render_click()

    assert has_element?(view, menu <> " [phx-value-needs_attention=true]", "● Attention")

    view |> element(menu <> " [phx-value-archived=true]") |> render_click()
    refute has_element?(view, "#branches-list .branch-link", "Review notes")
    assert {:ok, %{session: %{archived: false}}} = Daemon.get_session_detail(sid, opts)

    render_patch(view, ~p"/sessions/#{sid}?#{%{filter: "all"}}")
    refute has_element?(view, "#branches-list .branch-link", "Review notes")
    render_patch(view, ~p"/sessions/#{sid}?#{%{filter: "archived"}}")
    assert has_element?(view, menu <> " [phx-value-archived=false]", "Unarchive")
    assert has_element?(view, "#branches-list .branch-link", "Review notes")
    view |> element(menu <> " [phx-value-archived=false]") |> render_click()

    assert {:ok, %{session: %{archived: false, branches: [branch]}}} =
             Daemon.get_session_detail(sid, opts)

    assert branch.archived == false
  end

  test "an archived session exposes branch restore from the archived conversations sidebar",
       ctx do
    opts = ctx.daemon_opts
    {:ok, %{session: %{session_id: sid}}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)
    {:ok, _} = Daemon.archive_session(sid, %{"archived" => true}, opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, ~p"/sessions/#{sid}?#{%{filter: "archived"}}")
    menu = "#session-branch-actions-1"

    assert has_element?(view, ~s(#branches-list button[popovertarget="session-branch-actions-1"]))
    assert has_element?(view, menu <> " [phx-value-archived=false]", "Unarchive")
    view |> element(menu <> " [phx-value-archived=false]") |> render_click()

    assert {:ok, %{session: %{archived: false, branches: [branch]}}} =
             Daemon.get_session_detail(sid, opts)

    assert branch.archived == false
    refute has_element?(view, "#branches-list .branch-link")
    render_patch(view, ~p"/sessions/#{sid}")
    assert has_element?(view, "#branches-list .branch-link")
  end

  test "bare routes resume the newest branch without retargeting an open transcript", ctx do
    opts = ctx.daemon_opts
    {:ok, %{session: %{session_id: sid}}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)

    submit_note = fn cid, text ->
      assert {:ok, _} =
               Daemon.execute_command(
                 sid,
                 %{
                   "version" => 1,
                   "request_id" => text,
                   "conversation_id" => cid,
                   "command" => "submit",
                   "args" => %{"type" => "write", "content" => text}
                 },
                 opts
               )
    end

    submit_note.("1", "Inherited note")
    assert {:ok, %{items: [note]}} = Daemon.scan_entries(sid, "1", %{}, opts)

    assert {:ok, %{conversation_id: fork}} =
             Daemon.execute_command(
               sid,
               %{
                 "version" => 1,
                 "request_id" => "fork-for-resume",
                 "conversation_id" => "1",
                 "command" => "fork",
                 "args" => %{"at_entry_id" => note.id}
               },
               opts
             )

    submit_note.(fork, "Fork-only note")
    File.write!(Path.join(ctx.projects_dir, "notes.md"), "Review me")
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    bare_path = ~p"/sessions/#{sid}"
    root_path = ~p"/sessions/#{sid}/conversations/1"
    fork_path = ~p"/sessions/#{sid}/conversations/#{fork}"
    fork_transcript = ~s(#transcript-scroll[data-conversation-id="#{fork}"])
    root_transcript = ~s(#transcript-scroll[data-conversation-id="1"])

    assert get(conn, bare_path).resp_body =~ "Fork-only note"

    {:ok, workspace, _} = live(conn, ~p"/workspaces?#{%{path: ctx.projects_dir}}")

    {:ok, resumed, _} =
      workspace
      |> element(~s(#folder-sessions-list a[data-session-id="#{sid}"]))
      |> render_click()
      |> follow_redirect(conn, bare_path)

    assert has_element?(resumed, fork_transcript, "Fork-only note")

    {:ok, inbox, _} = live(conn, "/inbox")

    {:ok, explicit_root, _} =
      inbox
      |> element(~s(a[data-branch-session-id="#{sid}"][data-branch-id="1"]))
      |> render_click()
      |> follow_redirect(conn, root_path <> "?from=inbox")

    assert has_element?(explicit_root, root_transcript, "Inherited note")
    refute has_element?(explicit_root, "#entries-stream", "Fork-only note")
    GenServer.stop(resumed.pid)
    GenServer.stop(explicit_root.pid)

    {:ok, view, _} = live(conn, bare_path)
    assert has_element?(view, fork_transcript, "Fork-only note")

    {:ok, review, _} = live(conn, ~p"/sessions/#{sid}/review")
    assert has_element?(review, ~s(#review-session-link[href="#{fork_path}"]))
    {:ok, explicit_review, _} = live(conn, ~p"/sessions/#{sid}/review?conversation=1")
    assert has_element?(explicit_review, ~s(#review-session-link[href="#{root_path}"]))

    # New committed work on the original branch changes the default, not this client cursor.
    submit_note.("1", "Newer original note")
    render_patch(view, bare_path <> "?from=inbox&tag=release&file=notes.md")
    assert has_element?(view, fork_transcript, "Fork-only note")
    assert has_element?(view, "#session-file-review")
    refute has_element?(view, "#entries-stream", "Newer original note")

    assert Enum.any?(
             Registry.lookup(ctx.pubsub, {:conversation, sid, String.to_integer(fork)}),
             fn {pid, _} -> pid == view.pid end
           )

    assert Enum.any?(
             Registry.lookup(ctx.pubsub, {:conversation, sid, String.to_integer(fork)}),
             fn {pid, _} -> pid == chat_child(view).pid end
           )

    render_patch(view, fork_path)
    assert has_element?(view, fork_transcript)
    render_patch(view, bare_path)
    _ = :sys.get_state(chat_child(view).pid)
    assert has_element?(view, root_transcript, "Newer original note")
    refute has_element?(view, "#entries-stream", "Fork-only note")

    {:ok, explicit, _} = live(conn, fork_path)
    assert has_element?(explicit, fork_transcript, "Fork-only note")

    submit_note.(fork, "Latest note before archive")
    assert {:ok, _} = Daemon.archive_session(sid, %{"archived" => true}, opts)
    assert Registry.lookup(opts[:registry], {:session, sid}) == []
    {:ok, archived, _} = live(conn, bare_path)
    assert has_element?(archived, fork_transcript, "Latest note before archive")
    assert Registry.lookup(opts[:registry], {:session, sid}) == []
  end

  test "shows workspace screenshots and video in a committed assistant reply", ctx do
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id

    Fake.push_step(
      ctx.fake,
      {:reply, [], %{content: "![Desktop](workspace:preview.png)\n\n![Tour](workspace:tour.mp4)"}}
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{sid}")
    chat = chat_child(view)
    chat |> form("#composer-form", %{content: "Show me the workspace"}) |> render_submit()

    image = ~s(#entries-stream .entry-assistant img[alt="Desktop"])
    video = ~s(#entries-stream .entry-assistant video[aria-label="Tour"][controls])
    wait_until(fn -> has_element?(chat, image) and has_element?(chat, video) end)

    {:ok, reopened, _} = live(conn, "/sessions/#{sid}")
    assert has_element?(reopened, image)
    assert has_element?(reopened, video)
  end

  test "opens a workspace link alongside its transcript and preserves Inbox context", ctx do
    path = "guides/field notes.md"
    File.mkdir_p!(Path.join(ctx.projects_dir, "guides"))
    File.write!(Path.join(ctx.projects_dir, path), "# Field notes\n\nOne local file.\n")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id

    Fake.push_step(
      ctx.fake,
      {:reply, [], %{content: "[Open notes](workspace:guides/field%20notes.md)"}}
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{sid}?from=inbox&tag=release")
    chat = chat_child(view)
    chat |> form("#composer-form", %{content: "Show me the field notes"}) |> render_submit()

    link = "#entries-stream .entry-assistant a[data-review-link]"
    wait_until(fn -> has_element?(chat, link, "Open notes") end)
    view |> element(link, "Open notes") |> render_click()

    assert_patched(
      view,
      ~p"/sessions/#{sid}/conversations/1?#{%{file: path, from: "inbox", tag: "release"}}"
    )

    assert has_element?(view, ~s(#wb-pane-preview[data-pane-kind=file_preview]))
    assert has_element?(view, "#wb-pane-preview .wb-tab-title", "field notes.md")
    assert has_element?(view, ~s(#session-file-review[data-review-file="#{path}"]))
    refute has_element?(view, "#session-file-review h2")
    assert has_element?(chat, "#entries-stream .entry-user", "Show me the field notes")
    assert has_element?(view, "#session-file-review a", "Open full review")
    refute has_element?(view, "#session-file-review [data-review=save]:not([disabled])")

    assert Enum.any?(
             Registry.lookup(ctx.pubsub, {:conversation, sid, 1}),
             fn {pid, _} -> pid == view.pid end
           )

    assert Enum.any?(
             Registry.lookup(ctx.pubsub, {:conversation, sid, 1}),
             fn {pid, _} -> pid == chat.pid end
           )

    view |> element("#close-session-file-review") |> render_click()
    assert_patched(view, ~p"/sessions/#{sid}/conversations/1?#{%{from: "inbox", tag: "release"}}")
    refute has_element?(view, "#session-file-review")

    chat |> form("#composer-form", %{content: "/review #{path}"}) |> render_submit()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#session-file-review")
    assert {:ok, %{items: [_, _]}} = Daemon.scan_entries(sid, 1, %{}, ctx.daemon_opts)
  end

  test "processes fake generation live progress and commits assistant response without real LLM calls",
       %{
         conn: conn,
         projects_dir: projects_dir,
         owner_token: owner_token,
         daemon_opts: daemon_opts,
         fake: fake,
         pubsub: pubsub
       } do
    parent = self()
    gate_ref = make_ref()

    Fake.push_step(
      fake,
      {:gate,
       [
         %{type: :thinking_delta, text: "Checking project files...", metadata: %{}},
         %{type: :text_delta, text: "**Partial**\n\n```console\n$ mix test", metadata: %{}}
       ], parent, gate_ref,
       %{
         content: [
           %{type: "text", text: "**Partial answer complete.**\n\n```console\n$ mix test\n```"}
         ],
         finish_reason: "stop"
       }}
    )

    {:ok, %{session: session}} = Daemon.create_session(%{"cwd" => projects_dir}, daemon_opts)
    sid = session.session_id

    conn = log_in_owner(conn, owner_token)
    {:ok, view, _html} = live(conn, "/sessions/#{sid}")
    chat = chat_child(view)

    # Both WorkbenchLive (contextual) and EmbeddedSessionLive (chat peer) subscribe on H.PubSub
    pids = Registry.lookup(pubsub, {:conversation, sid, 1}) |> Enum.map(&elem(&1, 0))
    assert view.pid in pids
    assert chat.pid in pids

    # Submit user prompt
    chat
    |> form("#composer-form", %{content: "Hello fake model"})
    |> render_submit()

    assert_receive {:gate_entered, ^gate_ref, gate_pid}, 2_000

    # Wait briefly for ephemeral live progress frame to arrive
    wait_until(fn ->
      has_element?(chat, "#live-generation strong", "Partial") and
        has_element?(chat, "#live-generation .console-block code", "$ mix test")
    end)

    live_html = render(chat)
    refute live_html =~ "Checking project files..."
    code_copy = ~s([data-code-block] button[data-copy-btn][aria-label="Copy code"])
    assert has_element?(chat, "#live-generation " <> code_copy)

    assert has_element?(
             chat,
             ~s(.session-footer > #stop-btn.stop-run-compact[type="button"][phx-click="abort"][aria-label="Stop current run"] svg rect)
           )

    assert has_element?(
             chat,
             ~s(#composer-form .composer-send-actions #composer-stop-btn[type="button"][phx-click="abort"][aria-label="Stop current run"] svg rect)
           )

    assert has_element?(chat, "#composer-form .composer-send-actions #send-btn", "Queue")

    assert has_element?(
             chat,
             ~s(#composer-form .composer-send-actions #steer-btn[name="mode"][value="steer"]),
             "Steer"
           )

    refute has_element?(chat, ".tool-call-card")

    # Release gated fake provider to finish turn
    send(gate_pid, {:release, gate_ref})

    wait_until(fn ->
      html = render(chat)
      html =~ "Partial answer complete." and not (html =~ "assistant (live)")
    end)

    wait_until(fn ->
      has_element?(chat, "#send-btn", "Send") and
        not has_element?(chat, "#stop-btn, #composer-stop-btn, #steer-btn")
    end)

    final_html = render(chat)
    assert final_html =~ "Hello fake model"

    assert has_element?(
             chat,
             "#entries-stream .entry-assistant strong",
             "Partial answer complete."
           )

    assert has_element?(chat, "#entries-stream .console-block code", "$ mix test")
    assert has_element?(chat, "#entries-stream " <> code_copy)

    # Below-card toolbars carry raw copy text (plain for user, Markdown for assistant) and edit action
    assert has_element?(
             chat,
             ~s(#entries-stream .entry-user footer.entry-toolbar button[data-copy-btn][data-copy-text="Hello fake model"])
           )

    assert has_element?(
             chat,
             "#entries-stream .entry-user footer.entry-toolbar button[phx-click=edit_entry]"
           )

    assert has_element?(
             chat,
             "#entries-stream .entry-assistant footer.entry-toolbar button[data-copy-btn]"
           )

    raw_assistant_copy =
      final_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        "#entries-stream .entry-assistant footer.entry-toolbar button[data-copy-btn]"
      )
      |> LazyHTML.attribute("data-copy-text")

    assert raw_assistant_copy == ["**Partial answer complete.**\n\n```console\n$ mix test\n```"]
    assert length(Fake.requests(fake)) == 1
  end

  test "reopening Agent settings shows models added after the LiveView mounted", ctx do
    alias H.Provider.{ModelDiscovery, ReqLLM}

    model_id = "gpt-6.99-picker-test"
    owner = self()
    name = :hweb_picker_test_discovery

    fetch = fn
      :openai, _ ->
        send(owner, {:listing_started, self()})

        receive do
          :deliver_listing -> {:ok, [%{"id" => model_id, "name" => "New picker model"}]}
        end

      _, _ ->
        {:error, :not_configured}
    end

    start_supervised!(
      {ModelDiscovery, data_dir: ctx.data_dir, name: name, auto: true, fetch: fetch}
    )

    opts =
      Keyword.merge(ctx.daemon_opts,
        provider: ReqLLM,
        provider_config: %{provider: :openai},
        model_discovery: name,
        default_model: "openai:gpt-5.4"
      )

    Application.put_env(:harness_web, :daemon_opts, opts)
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)

    {:ok, view, _} =
      live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{session.session_id}")

    open_panel = ~s(#session-agent button[phx-click="open_agent_settings"])
    option = ~s(#model-select option[value="openai:#{model_id}"])
    view |> element(open_panel) |> render_click()
    refute has_element?(view, option)

    assert_receive {:listing_started, worker}
    send(worker, :deliver_listing)
    wait_until(fn -> Enum.any?(Daemon.list_models(opts), &(&1.id == "openai:#{model_id}")) end)

    view |> element(open_panel) |> render_click()
    assert has_element?(view, option, "New picker model")
    assert has_element?(view, ~s(#model-select option[value="openai:gpt-5.4"][selected]))
  end

  test "opens the composer on a new session with a compact header and on-demand settings",
       ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Release notes"}, ctx.daemon_opts)

    {:ok, view, _} =
      live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{session.session_id}")

    assert has_element?(view, ".app-bar h1", "Release notes")
    assert has_element?(view, "#session-app-bar:not([phx-hook])")
    assert has_element?(view, "#session-workbench[phx-hook=WorkbenchHeaderProximity]")
    assert has_element?(view, ~s(.app-bar button[popovertarget="app-menu"]))
    refute has_element?(view, "#session-layout-button")
    refute has_element?(view, ~s(.app-bar button[popovertarget="session-layout-menu"]))
    assert has_element?(view, ~s(.app-bar button[popovertarget="session-actions"]))
    assert has_element?(view, "#app-menu #wb-add-workspaces-pane", "Workspaces")
    assert has_element?(view, "#app-menu #wb-add-inbox-pane", "Sessions")
    assert has_element?(view, ~s(#app-menu a[href="/inbox"]), "Inbox")
    assert has_element?(view, "#app-menu #app-logout-submit", "Sign out")
    refute has_element?(view, "#session-details-button")
    refute has_element?(view, "[data-session-sidebar-toggle]")

    assert has_element?(
             view,
             "#wb-pane-sidebar aside#session-details:not([hidden]) #session-tags-form"
           )

    refute has_element?(view, "aside#session-details header")
    assert has_element?(view, "aside#session-details #session-agent")
    assert has_element?(view, "#wb-pane-conversations #branches-list")
    assert has_element?(view, "#wb-pane-inbox #session-inbox-switcher")
    refute has_element?(view, "#session-agent h3")

    assert has_element?(
             view,
             ~s(#session-agent button[phx-click="open_agent_settings"][aria-controls="agent-options"][aria-label="Change agent settings"] svg)
           )

    assert has_element?(view, "#session-agent .session-agent-summary .session-agent-provider")
    assert has_element?(view, "#session-agent .session-agent-summary strong")
    assert has_element?(view, "#session-agent .session-agent-summary .session-agent-effort")
    refute has_element?(view, "#sidebar-settings-link")

    assert has_element?(view, "#app-menu #wb-add-settings-pane", "Settings")
    refute has_element?(view, ~s(#app-menu a[href="/settings"]))
    refute has_element?(view, ~s(#app-menu a[href="/settings/providers"]))
    refute has_element?(view, ".app-bar .inbox-caret")
    refute has_element?(view, ".app-bar > a")
    refute has_element?(view, ".app-bar select")
    refute has_element?(view, "#transcript-scroll #composer-form")
    assert has_element?(view, "details#reply[open]")
    assert has_element?(view, "details#reply #composer-form textarea[name=content]")
    assert has_element?(view, ~s(#composer-form [phx-click="open_agent_settings"]))
    refute has_element?(view, "dialog#agent-options")
    assert has_element?(view, ~s(#composer-harness-select option[value="coding"][selected]))
    assert has_element?(view, ~s(#composer-harness-select option[value="code_mode"]))

    chat_child(view)
    |> element(~s(#composer-form [phx-click="open_agent_settings"]))
    |> render_click()

    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-agent-options #agent-options #agent-config-form")
  end

  test "New creates an empty session in the same folder without starting work", ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, title: "Release notes"}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}?from=inbox")

    {:error, {:live_redirect, %{to: path}}} =
      view |> element("#session-actions #session-new-button") |> render_click()

    uri = URI.parse(path)
    sid = String.replace_prefix(uri.path, "/sessions/", "")
    assert sid != session.session_id
    assert uri.query == "from=inbox"
    {:ok, %{session: new_session}} = Daemon.get_session_detail(sid, ctx.daemon_opts)
    assert {new_session.env_id, new_session.cwd} == {session.env_id, session.cwd}
    {:ok, new_view, _} = live(conn, path)
    assert has_element?(new_view, "#reply[open]")
    refute has_element?(new_view, "#entries-stream > *")
    assert Fake.requests(ctx.fake) == []
  end

  test "session tags add and remove in place, report invalid tags, and survive reopening", ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{cwd: ctx.projects_dir, tags: ["keep"]}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    path = "/sessions/#{session.session_id}"
    {:ok, view, _} = live(conn, path)

    view |> form("#session-tags-form", %{tags: " added tag, keep, "}) |> render_submit()
    assert has_element?(view, ~s(#session-tags-form button[aria-label="Remove tag added tag"]))
    assert has_element?(view, ~s(#session-tags-form button[aria-label="Remove tag keep"]))

    assert view
           |> form("#session-tags-form", %{tags: String.duplicate("a", 65)})
           |> render_submit() =~ "must be 1–64 characters without commas or control characters"

    view |> element(~s(#session-tags-form button[aria-label="Remove tag keep"])) |> render_click()
    refute has_element?(view, "#session-tags-form [role=alert]")

    {:ok, reopened, _} = live(conn, path)

    assert has_element?(
             reopened,
             ~s(#session-tags-form button[aria-label="Remove tag added tag"])
           )

    refute has_element?(reopened, ~s(#session-tags-form button[aria-label="Remove tag keep"]))
  end

  test "provider filters the model list without changing the conversation", ctx do
    id = "example-router:vendor/Exact-Model"

    models =
      Fake.list_models(%{}) ++
        [
          %{
            id: id,
            provider: "example-router",
            provider_name: "Example Model Router",
            name: "Exact Model",
            unavailable_reason: "API key required"
          }
        ]

    opts = Keyword.update!(ctx.daemon_opts, :provider_config, &Map.put(&1, :models, models))
    Application.put_env(:harness_web, :daemon_opts, opts)

    assert {:ok, %{session: session}} = Daemon.create_session(%{"cwd" => ctx.projects_dir}, opts)
    sid = session.session_id
    {:ok, view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{sid}")
    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, ~s(#provider-select option[value="fake"][selected]))
    assert has_element?(view, ~s(#model-select option[value="fake:coder"][selected]))

    view |> form("#provider-filter-form", %{provider: "example-router"}) |> render_change()

    assert has_element?(
             view,
             ~s(#provider-select option[value="example-router"][selected]),
             "Example Model Router"
           )

    assert has_element?(view, "#active-model-note", "fake:coder")
    refute has_element?(view, ~s(#model-select option[value="fake:coder"]))

    assert has_element?(
             view,
             ~s(#model-select option[value="#{id}"]),
             "Exact Model · unavailable"
           )

    # A thinking event includes the model field in the browser form, but does not change it.
    render_change(element(view, "#agent-config-form"), %{
      "_target" => ["thinking"],
      "model" => id,
      "thinking" => "high"
    })

    wait_until(fn -> has_element?(view, ~s(#thinking-select option[value="high"][selected])) end)
    assert has_element?(view, "#active-model-note", "fake:coder")

    render_change(element(view, "#agent-config-form"), %{
      "_target" => ["model"],
      "model" => id,
      "thinking" => "off"
    })

    wait_until(fn -> has_element?(view, ~s(#model-select option[value="#{id}"][selected])) end)
    assert has_element?(view, ~s(#thinking-select option[value="high"][selected]))
    assert has_element?(view, "#model-unavailable-note", "API key required")

    # A fresh view reads the exact qualified model back from the daemon.
    {:ok, new_view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{sid}")
    assert has_element?(new_view, ~s(#model-select option[value="#{id}"][selected]))
  end

  test "shows provider backoff as active retrying work and clears it on success", %{
    conn: conn,
    projects_dir: cwd,
    owner_token: token,
    daemon_opts: opts,
    fake: fake
  } do
    gate = make_ref()

    Fake.push_step(
      fake,
      {:error, %{code: "http_429", message: "Monthly spending cap reached", retryable: true}}
    )

    Fake.push_step(
      fake,
      {:gate, [], self(), gate, %{content: [%{type: "text", text: "Recovered after rate limit"}]}}
    )

    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => cwd}, Keyword.put(opts, :retry_backoff_ms, 300))

    {:ok, view, _} = live(log_in_owner(conn, token), "/sessions/#{session.session_id}")
    chat = chat_child(view)
    chat |> form("#composer-form", %{content: "Retry this work"}) |> render_submit()
    wait_until(fn -> has_element?(chat, "#retry-banner", "Monthly spending cap reached") end)
    assert has_element?(chat, "#retry-banner", "Waiting 1s")
    assert has_element?(chat, "#stop-btn")
    refute has_element?(chat, "#continue-run-btn")
    refute has_element?(chat, "#run-failure-banner")
    assert_receive {:gate_entered, ^gate, pid}, 2_000
    wait_until(fn -> has_element?(chat, "#retry-banner", "Retry request in progress") end)
    send(pid, {:release, gate})
    wait_until(fn -> has_element?(chat, "#entries-stream", "Recovered after rate limit") end)
    refute has_element?(chat, "#retry-banner")
    assert length(Fake.requests(fake)) == 2
  end

  test "supports configure, steer, abort, fork, and resnapshot on sequence gap", %{
    conn: conn,
    projects_dir: projects_dir,
    owner_token: owner_token,
    daemon_opts: daemon_opts,
    fake: fake
  } do
    parent = self()
    gate1 = make_ref()
    gate2 = make_ref()

    Fake.push_step(
      fake,
      {:gate, [%{type: :text_delta, text: "First run...", metadata: %{}}], parent, gate1,
       %{content: [%{type: "text", text: "First done."}], finish_reason: "stop"}}
    )

    Fake.push_step(
      fake,
      {:gate, [%{type: :text_delta, text: "Steered run...", metadata: %{}}], parent, gate2,
       %{content: [%{type: "text", text: "Steered done."}], finish_reason: "stop"}}
    )

    {:ok, %{session: session}} = Daemon.create_session(%{"cwd" => projects_dir}, daemon_opts)
    sid = session.session_id

    conn = log_in_owner(conn, owner_token)
    {:ok, view, _html} = live(conn, "/sessions/#{sid}")

    # Configure model and thinking
    view |> element("#session-agent-settings") |> render_click()

    view
    |> form("#agent-config-form", %{model: "fake:chat", thinking: "high"})
    |> render_change()

    wait_until(fn ->
      render(view) =~ ~s(value="fake:chat" selected)
    end)

    view |> element(~s(.wb-tab[data-tab-pane-id="chat"] .wb-tab-btn)) |> render_click()
    chat = chat_child(view)

    # Start turn 1
    chat
    |> form("#composer-form", %{content: "Initial prompt"})
    |> render_submit()

    assert_receive {:gate_entered, ^gate1, pid1}, 2_000

    # Steer while busy
    wait_until(fn -> has_element?(chat, "#steer-btn") end)

    chat
    |> form("#composer-form", %{content: "Steer now"})
    |> put_submitter("#steer-btn")
    |> render_submit()

    send(pid1, {:release, gate1})
    assert_receive {:gate_entered, ^gate2, _pid2}, 2_000

    # Abort active steered run from the composer, without submitting the draft.
    chat
    |> element("#composer-stop-btn")
    |> render_click()

    wait_until(fn ->
      not has_element?(chat, "#stop-btn") and render(chat) =~ "First done."
    end)

    # Simulate sequence gap -> triggers clean resnapshot without crashing
    send(chat.pid, {:commit_frame, 999, JSON.encode!(%{"seq" => 999, "appended_entries" => []})})
    assert render(chat) =~ "Initial prompt"

    # Fork from the first assistant reply (the aborted generation may also have a row).
    [assistant_id | _] =
      render(chat)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#entries-stream .entry-assistant")
      |> LazyHTML.attribute("id")

    chat
    |> element("##{assistant_id} .fork-btn")
    |> render_click()

    patch_path = assert_patch(view)
    assert patch_path =~ ~r"^/sessions/#{Regex.escape(sid)}/conversations/\d+$"
    forked_cid = patch_path |> String.split("/") |> List.last()
    assert forked_cid != "1"
    assert has_element?(view, "#hdr-conv", "conv: ##{forked_cid}")
  end

  test "renders parent session breadcrumb on subsessions and toggles hierarchical subsessions in sidebar",
       %{
         conn: conn,
         projects_dir: projects_dir,
         owner_token: owner_token,
         daemon_opts: daemon_opts
       } do
    {:ok, %{session: parent_session}} =
      Daemon.create_session(%{"cwd" => projects_dir, "title" => "Coordinator"}, daemon_opts)

    {:ok, %{session: child_session}} =
      Daemon.create_session(
        %{
          "cwd" => projects_dir,
          "title" => "Worker Lane",
          "role" => "subagent",
          "parent" => %{
            "session_id" => parent_session.session_id,
            "conversation_id" => "1"
          }
        },
        daemon_opts
      )

    conn = log_in_owner(conn, owner_token)
    {:ok, view, _html} = live(conn, "/sessions/#{child_session.session_id}")

    expected_href = "/sessions/#{parent_session.session_id}/conversations/1"

    assert has_element?(
             view,
             ~s(#header-parent-session-link[href="#{expected_href}"]),
             parent_session.session_id
           )

    assert has_element?(
             view,
             ~s(#sidebar-parent-lineage a[href="#{expected_href}"]),
             parent_session.session_id
           )

    {:ok, %{session: sibling}} =
      Daemon.create_session(
        %{
          "cwd" => projects_dir,
          "role" => "subagent",
          "parent" => %{"session_id" => parent_session.session_id, "conversation_id" => "1"}
        },
        daemon_opts
      )

    # Both the current subsession and sibling subsessions appear under the parent once toggled on.
    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{parent_session.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{child_session.session_id}"])
           )

    wait_until(fn -> has_element?(view, "#session-sidebar-subsessions-toggle", "2") end)

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{sibling.session_id}"])
           )

    view |> element("#session-sidebar-subsessions-toggle") |> render_click()

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree .inbox-subsession-list a[data-session-id="#{sibling.session_id}"])
           )

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree .inbox-subsession-list a[data-session-id="#{child_session.session_id}"].is-current[aria-current="page"])
           )
  end

  test "Edit preloads a user prompt and sends its replacement on a fork, not the original branch",
       ctx do
    for reply <- ["Prefix reply", "Original reply", "Fork reply"] do
      Fake.push_step(ctx.fake, {:reply, [], %{content: reply}})
    end

    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    path = "/sessions/#{session.session_id}"
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, path)
    chat = chat_child(view)

    for {prompt, reply} <- [{"Prefix", "Prefix reply"}, {"Original prompt", "Original reply"}] do
      chat |> form("#composer-form", %{content: prompt}) |> render_submit()
      wait_until(fn -> has_element?(chat, ".entry-assistant", reply) end)
    end

    chat |> form("#composer-form", %{content: "Unrelated draft"}) |> render_change()
    doc = LazyHTML.from_fragment(render(chat))

    [_, original_id] =
      LazyHTML.query(doc, ".entry-user .edit-btn") |> LazyHTML.attribute("phx-value-entry_id")

    edit = element(chat, ~s(.entry-user .edit-btn[phx-value-entry_id="#{original_id}"]), "Edit")
    render_click(edit)
    assert_push_event(chat, "set_draft", %{text: "Original prompt", open_reply: true})
    assert has_element?(chat, "#fork-edit-banner", "Editing prompt ##{original_id}")
    refute has_element?(chat, ".entry-user .fork-btn")

    render_submit(chat, "submit", %{
      "destination" => "#{session.session_id}:1",
      "content" => "Stale"
    })

    assert length(Fake.requests(ctx.fake)) == 2

    chat |> element("#cancel-fork-edit-btn") |> render_click()
    assert_push_event(chat, "set_draft", %{text: "Unrelated draft"})
    refute has_element?(chat, "#fork-edit-banner")
    render_click(edit)

    # Command-looking text is still a prompt when editing.
    chat |> form("#composer-form", %{content: "/tree revised"}) |> render_submit()
    assert assert_patch(view) =~ ~r"^#{Regex.escape(path)}/conversations/\d+$"
    wait_until(fn -> has_element?(chat, ".entry-assistant", "Fork reply") end)
    assert has_element?(chat, ".entry-user", "Prefix")
    assert has_element?(chat, ".entry-user", "/tree revised")
    refute has_element?(chat, ".entry-user", "Original prompt")
    refute has_element?(chat, ".entry-assistant", "Original reply")

    {:ok, original, _} = live(conn, path <> "/conversations/1")
    assert has_element?(original, ".entry-user", "Original prompt")
    assert has_element?(original, ".entry-assistant", "Original reply")
    refute has_element?(original, ".entry-user", "/tree revised")
  end

  test "editing the first prompt creates a new session in the same workspace on Send", ctx do
    Fake.push_step(ctx.fake, {:reply, [], %{content: "First answer"}})
    Fake.push_step(ctx.fake, {:reply, [], %{content: "New answer"}})

    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    path = "/sessions/#{session.session_id}"
    {:ok, view, _} = live(conn, path)
    chat = chat_child(view)

    chat |> form("#composer-form", %{content: "First prompt"}) |> render_submit()
    wait_until(fn -> has_element?(chat, ".entry-assistant", "First answer") end)
    chat |> element(".entry-user .edit-btn") |> render_click()
    assert_push_event(chat, "set_draft", %{text: "First prompt", open_reply: true})
    assert has_element?(chat, "#fork-edit-banner", "will start a new session")
    assert length(Fake.requests(ctx.fake)) == 1

    assert {:error, {:live_redirect, %{to: new_path}}} =
             chat |> form("#composer-form", %{content: "New first prompt"}) |> render_submit()

    assert new_path != path
    {:ok, fork, _} = live(conn, new_path)
    wait_until(fn -> has_element?(fork, ".entry-assistant", "New answer") end)
    assert has_element?(fork, ".entry-user", "New first prompt")

    assert {:ok, %{session: new_session}} =
             Daemon.get_session_detail(
               String.replace_prefix(URI.parse(new_path).path, "/sessions/", ""),
               ctx.daemon_opts
             )

    assert {new_session.env_id, new_session.cwd} == {session.env_id, session.cwd}
  end

  test "updates one subagent bubble and keeps the surrounding assistant prose separate", ctx do
    {:ok, %{session: parent}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir, "title" => "Parent"}, ctx.daemon_opts)

    {:ok, %{session: child}} =
      Daemon.create_session(
        %{
          "cwd" => ctx.projects_dir,
          "title" => "Explorer Child",
          "role" => "subagent",
          "parent" => %{"session_id" => parent.session_id, "conversation_id" => "1"}
        },
        ctx.daemon_opts
      )

    catalog = Keyword.fetch!(ctx.daemon_opts, :catalog)
    prompt = "Inspect the project modules."
    prose = "I’ll keep the existing attachment flow."
    call_id = "call_sub_1"

    {:ok, wb_view, _} =
      live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{parent.session_id}")

    view = chat_child(wb_view)

    send_commit(
      view,
      2,
      [
        %{
          id: "2",
          kind: "assistant",
          data: %{
            text: prose,
            tool_calls: [
              %{id: call_id, name: "subagent", arguments: %{prompt: prompt, title: "Check tests"}}
            ]
          }
        }
      ],
      %{"tools" => %{call_id => %{name: "subagent", status: "pending"}}}
    )

    bubble = "#entry-subagent-call-2-0"
    assert has_element?(view, "#entry-2.entry-assistant .markdown", prose)
    refute has_element?(view, "#entry-2 .subagent-card")
    assert has_element?(view, bubble <> " .subagent-status-pill", "pending")

    send_commit(view, 3, [], %{
      "tools" => %{
        call_id => %{
          name: "subagent",
          status: "waiting",
          task_id: "12",
          child_session_id: child.session_id
        }
      }
    })

    _ = render(view)

    assert {:ok, _} =
             Catalog.report_runtime(catalog, child.session_id, %{
               active: true,
               attention: "running",
               activity_kind: "tool",
               activity_label: "read"
             })

    wait_until(fn -> has_element?(view, bubble <> " .subagent-status-pill", "running") end)
    refute has_element?(view, bubble, "running · read")
    assert has_element?(view, bubble <> " .subagent-card-title", "Check tests")
    assert has_element?(view, bubble <> " .subagent-card-preview", prompt)

    assert has_element?(
             view,
             bubble <> ~s( footer .fork-btn + a[href="/sessions/#{child.session_id}"]),
             "Open subsession"
           )

    refute has_element?(view, "#live-subagents, #live-activity")
    wait_banner = "#subagent-wait-#{call_id}"
    assert has_element?(view, "#subagent-waits > strong", "Waiting on 1 subagent")
    assert has_element?(view, wait_banner <> " a", "Explorer Child")
    refute has_element?(view, "#live-active-tools")
    assert has_element?(view, bubble <> " > details > summary .activity-spinner")
    refute has_element?(view, bubble <> " > details[open]")
    assert has_element?(view, "#abort-task-12[phx-value-task-id=\"12\"]")
    assert has_element?(view, bubble <> " details #abort-subagent-12[phx-value-task-id=\"12\"]")

    send(
      view.pid,
      {:ephemeral_frame,
       JSON.encode!(%{
         "base_seq" => 3,
         "doc_ops" => %{
           "live" => [
             [
               "set",
               ["subagent_waits"],
               %{
                 call_id => %{"conversation_id" => "2", "detail" => "Retry 1/3 · quota · waiting"}
               }
             ]
           ]
         }
       })}
    )

    assert has_element?(view, wait_banner, "Retry 1/3 · quota · waiting")

    assert has_element?(
             view,
             wait_banner <> ~s( a[href="/sessions/#{child.session_id}/conversations/2"])
           )

    send_commit(
      view,
      4,
      [
        %{
          id: "4",
          kind: "tool_result",
          data: %{
            tool_call_id: call_id,
            name: "subagent",
            content: "Found 3 matching modules.",
            details: %{child_session_id: child.session_id, status: "placed"}
          }
        },
        %{id: "5", kind: "assistant", data: %{text: "I’ll review the findings."}}
      ],
      %{}
    )

    _ = render(view)

    assert {:ok, _} =
             Catalog.report_runtime(catalog, child.session_id, %{active: false, attention: "idle"})

    wait_until(fn -> has_element?(view, bubble <> " .subagent-status-pill", "idle") end)
    refute has_element?(view, wait_banner)
    refute has_element?(view, "#subagent-waits")
    refute has_element?(view, bubble <> " summary .activity-spinner")
    refute has_element?(view, bubble <> " [phx-click=abort_task]")
    assert has_element?(view, bubble <> ~s( footer [data-copy-text="#{prompt}"]))
    assert has_element?(view, bubble <> ~s( footer .fork-btn[phx-value-entry_id="4"]))

    html = render(view)
    doc = LazyHTML.from_fragment(html)

    assert LazyHTML.query(doc, "#entries-stream > *") |> LazyHTML.attribute("id") ==
             ["entry-2", "entry-subagent-call-2-0", "entry-5"]

    assert LazyHTML.query(doc, bubble <> " .badge") |> LazyHTML.text() == "idle"
    refute html =~ "Subagent Output"
    refute html =~ "Found 3 matching modules."

    # A follow-up to the same child must abort its new task, not the spawn task.
    send_commit(
      view,
      5,
      [
        %{
          id: "6",
          kind: "assistant",
          data: %{
            tool_calls: [
              %{
                id: "follow-up",
                name: "subagent",
                arguments: %{session_id: child.session_id, mode: "await"}
              }
            ]
          }
        }
      ],
      %{
        "tools" => %{
          "follow-up" => %{
            name: "subagent",
            status: "waiting",
            task_id: "22",
            child_session_id: child.session_id
          }
        }
      }
    )

    # Catalog is still idle while the parent has an active wait task.
    assert has_element?(view, bubble <> " .subagent-status-pill", "idle")
    assert has_element?(view, bubble <> " #abort-subagent-22[phx-value-task-id=\"22\"]")

    assert {:ok, _} =
             Catalog.report_runtime(catalog, child.session_id, %{
               active: true,
               attention: "running"
             })

    wait_until(fn ->
      has_element?(view, bubble <> " #abort-subagent-22[phx-value-task-id=\"22\"]")
    end)

    refute has_element?(view, bubble <> " #abort-subagent-12")
    assert has_element?(view, "#subagent-waits #abort-task-22[phx-value-task-id=\"22\"]")
  end

  test "loading earlier subagent calls replaces the result-only bubble with the original prompt",
       ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    sid = session.session_id
    server = {:via, Registry, {ctx.daemon_opts[:registry], {:session, sid}}}

    assert {:ok, _} =
             H.Session.Server.seed_entries(
               server,
               [
                 %{
                   kind: "assistant",
                   data: %{
                     "text" => "Delegating",
                     "tool_calls" => [
                       %{
                         "name" => "subagent",
                         "id" => "delegate",
                         "arguments" => %{"title" => "Worker", "prompt" => "Original task"}
                       }
                     ]
                   }
                 }
               ] ++
                 List.duplicate(%{kind: "system", data: %{}}, 50) ++
                 [
                   %{
                     kind: "tool_result",
                     data: %{
                       "name" => "subagent",
                       "tool_call_id" => "delegate",
                       "details" => %{"child_session_id" => "worker"}
                     }
                   }
                 ]
             )

    {:ok, view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{sid}")
    chat = chat_child(view)
    assert has_element?(chat, "[id^=entry-subagent-result-] .subagent-status-pill", "done")
    refute has_element?(chat, ".entry-subagent [data-copy-btn]")

    chat |> element("#load-earlier-btn") |> render_click()
    refute has_element?(chat, "[id^=entry-subagent-result-]")
    assert has_element?(chat, ".entry-assistant .markdown", "Delegating")
    assert has_element?(chat, ".entry-subagent .subagent-card-title", "Worker")
    assert has_element?(chat, ~s(.entry-subagent [data-copy-text="Original task"]))
  end

  test "workspace wait links to the holder and offers cancel and stop-holder actions", %{
    conn: conn,
    projects_dir: cwd,
    owner_token: token,
    daemon_opts: opts,
    fake: fake
  } do
    {:ok, %{session: %{session_id: holder_sid}}} =
      Daemon.create_session(%{"cwd" => cwd, "session_id" => "holder"}, opts)

    {:ok, _} =
      Daemon.execute_command(
        holder_sid,
        %{
          "version" => 1,
          "request_id" => "holder-note",
          "conversation_id" => 1,
          "command" => "submit",
          "args" => %{"type" => "write", "content" => "Holder transcript"}
        },
        opts
      )

    {:ok, %{items: [note]}} = Daemon.scan_entries(holder_sid, 1, %{}, opts)

    {:ok, %{conversation_id: holder_cid}} =
      Daemon.execute_command(
        holder_sid,
        %{
          "version" => 1,
          "request_id" => "holder-fork",
          "conversation_id" => 1,
          "command" => "fork",
          "args" => %{"at_entry_id" => note.id}
        },
        opts
      )

    holder = {holder_sid, String.to_integer(holder_cid)}
    {:ok, canonical_cwd} = H.ExecutionEnv.canonical_path(H.ExecutionEnv.Host.new(cwd), cwd)
    lease_key = {"host", canonical_cwd}
    :ok = H.WorkspaceLease.acquire(opts[:workspace_lease], lease_key, holder, self())

    for call <- ["first", "second"] do
      Fake.push_step(
        fake,
        {:reply, [],
         %{
           content: [],
           tool_calls: [
             %{id: call, name: "write", arguments: %{"path" => "marker", "content" => "ran"}}
           ],
           finish_reason: "tool_calls"
         }}
      )
    end

    Fake.push_step(fake, {:reply, [], %{content: [%{type: "text", text: "Finished waiting"}]}})
    {:ok, %{session: session}} = Daemon.create_session(%{"cwd" => cwd}, opts)
    conn = log_in_owner(conn, token)
    waiter_path = ~p"/sessions/#{session.session_id}?from=inbox"
    holder_path = ~p"/sessions/#{holder_sid}/conversations/#{holder_cid}?from=inbox"
    {:ok, view, _} = live(conn, waiter_path)
    chat = chat_child(view)
    chat |> form("#composer-form", %{content: "First attempt"}) |> render_submit()
    wait_until(fn -> has_element?(chat, "#workspace-wait") end)

    {:ok, holder_view, _html} =
      chat
      |> element("#workspace-holder-link")
      |> render_click()
      |> follow_redirect(conn, holder_path)

    assert has_element?(holder_view, "#session-details .session-id-label", "id: #{holder_sid}")
    assert has_element?(holder_view, "#session-details #hdr-conv", "conv: ##{holder_cid}")
    assert has_element?(holder_view, ~s(#app-menu a[href="/inbox"]))

    {:ok, view, _} = live(conn, waiter_path)
    chat = chat_child(view)
    assert has_element?(chat, "#workspace-wait")
    assert has_element?(chat, "#live-activity[data-status=waiting] summary", "1 tool call")
    refute has_element?(chat, "#live-activity .activity-spinner")
    refute has_element?(chat, "#entries-stream .entry-assistant")
    assert has_element?(chat, "#stop-holder-btn", "Stop holder and acquire")
    chat |> element("#cancel-wait-btn") |> render_click()
    wait_until(fn -> not has_element?(chat, "#workspace-wait") end)

    wait_until(fn ->
      has_element?(chat, "#live-activity[data-status=paused] summary", "1 tool call")
    end)

    refute File.exists?(Path.join(cwd, "marker"))
    refute_receive {:stop_workspace_holder, _, _, _}, 0

    chat |> form("#composer-form", %{content: "Second attempt"}) |> render_submit()
    wait_until(fn -> has_element?(chat, "#workspace-wait") end)
    chat |> element("#stop-holder-btn") |> render_click()
    assert_receive {:stop_workspace_holder, ^lease_key, ^holder, _}
    :ok = H.WorkspaceLease.release(opts[:workspace_lease], lease_key, holder)
    wait_until(fn -> render(chat) =~ "Finished waiting" end)
    refute has_element?(chat, "#workspace-wait")

    assert has_element?(
             chat,
             "#entries-stream .activity-line summary",
             "1 tool call"
           )

    refute has_element?(chat, "#entries-stream .entry-tool_result")
    assert File.read!(Path.join(cwd, "marker")) == "ran"
  end

  test "spins during tool work and only shows the count until calls are inspected", %{
    conn: conn,
    projects_dir: cwd,
    owner_token: token,
    daemon_opts: opts,
    fake: fake
  } do
    parent = self()
    gate_ref = make_ref()

    Fake.push_step(
      fake,
      {:gate,
       [%{type: :tool_call_delta, id: "read-1", name: "read", args_delta: "hidden arguments"}],
       parent, gate_ref,
       %{
         tool_calls: [%{id: "read-1", name: "read", arguments: %{"path" => "missing.txt"}}],
         finish_reason: "tool_calls"
       }}
    )

    Fake.push_step(fake, {:reply, [], %{content: [%{type: "text", text: "Final answer"}]}})

    {:ok, %{session: session}} = Daemon.create_session(%{"cwd" => cwd}, opts)
    {:ok, view, _} = live(log_in_owner(conn, token), "/sessions/#{session.session_id}")
    chat = chat_child(view)
    chat |> form("#composer-form", %{content: "A question"}) |> render_submit()
    assert_receive {:gate_entered, ^gate_ref, gate_pid}, 2_000

    wait_until(fn ->
      has_element?(chat, "#live-activity[data-status=working] .activity-spinner") and
        has_element?(chat, "#live-activity details:not([open]) > summary", "1 tool call")
    end)

    refute has_element?(chat, "#live-generation")
    refute render(chat) =~ "hidden arguments"

    chat |> element("#live-activity button", "read") |> render_click()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#wb-pane-tool-inspection[data-pane-kind=tool_inspection]")
    assert has_element?(view, "#tool-inspection pre", "hidden arguments")
    send(gate_pid, {:release, gate_ref})

    wait_until(fn -> has_element?(chat, "#entries-stream .entry-assistant", "Final answer") end)
    assert has_element?(chat, "#entries-stream .activity-line summary", "1 tool call")
    refute has_element?(chat, "#entries-stream .activity-spinner")
    refute render(chat) =~ "missing.txt"

    chat |> element("#entries-stream .activity-line button", "read") |> render_click()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#tool-inspection pre", ~s("path": "missing.txt"))
    assert has_element?(view, "#tool-inspection pre", "Failed to read missing.txt")
  end

  test "merges calls and results across Load earlier without exposing tool bodies up front",
       ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    sid = session.session_id
    server = {:via, Registry, {ctx.daemon_opts[:registry], {:session, sid}}}

    entries =
      [
        %{kind: "user", data: %{"content" => "First **prompt**"}},
        %{
          kind: "assistant",
          data: %{
            "tool_calls" => [
              %{"id" => "read-1", "name" => "read", "arguments" => %{"path" => "a.txt"}},
              %{"id" => "read-2", "name" => "read", "arguments" => %{"path" => "b.txt"}}
            ]
          }
        }
      ] ++
        for(_ <- 1..50, do: %{kind: "system", data: %{"content" => "Hidden system text"}}) ++
        [
          %{
            kind: "tool_result",
            data: %{"tool_call_id" => "read-2", "name" => "read", "content" => "Hidden success"}
          },
          %{
            kind: "tool_result",
            data: %{
              "tool_call_id" => "read-1",
              "name" => "read",
              "content" => "Hidden <script>bad()</script>",
              "is_error" => true
            }
          },
          %{kind: "assistant", data: %{"content" => "Done"}}
        ]

    assert {:ok, %{seeded: 55}} = H.Session.Server.seed_entries(server, entries)
    {:ok, view, html} = live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{sid}")
    chat = chat_child(view)
    refute html =~ "Hidden"
    refute has_element?(chat, ".entry-user")

    assert has_element?(
             chat,
             "#entries-stream > .activity-line summary",
             "2 tool calls"
           )

    chat |> element("#entries-stream .activity-line li:first-child button") |> render_click()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#tool-inspection pre", "Hidden success")
    refute has_element?(view, "#tool-inspection pre", "b.txt")

    chat |> element("#load-earlier-btn") |> render_click()

    assert has_element?(chat, "#entries-stream > :nth-child(1).entry-user", "First **prompt**")

    assert has_element?(
             chat,
             "#entries-stream > :nth-child(2).activity-line summary",
             "2 tool calls"
           )

    chat |> element("#entries-stream .activity-line li:first-child button") |> render_click()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#tool-inspection pre", ~s("path": "a.txt"))
    assert has_element?(view, "#tool-inspection pre", "Hidden <script>bad()</script>")
    refute has_element?(view, "#tool-inspection script")

    chat |> element("#entries-stream .activity-line li:nth-child(2) button") |> render_click()
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#tool-inspection pre", ~s("path": "b.txt"))
    assert has_element?(view, "#tool-inspection pre", "Hidden success")

    assert LazyHTML.text(
             LazyHTML.query(
               LazyHTML.from_fragment(render(chat)),
               "#entries-stream .activity-line summary"
             )
           )
           |> String.trim() == "2 tool calls"

    assert has_element?(chat, "#entries-stream > :nth-child(3).entry-assistant", "Done")
    refute has_element?(chat, "#entries-stream > :nth-child(4)")
    refute has_element?(chat, "#load-earlier-btn")
  end

  test "compaction markers show full checkpoints and fork through the selected checkpoint", ctx do
    {:ok, %{session: %{session_id: sid}}} =
      Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)

    server = {:via, Registry, {ctx.daemon_opts[:registry], {:session, sid}}}
    summary = "Checkpoint **context** retained for the next turn."

    assert {:ok, %{seeded: 2}} =
             H.Session.Server.seed_entries(server, [
               %{kind: "user", data: %{"content" => "Earlier prompt"}},
               %{kind: "compaction", data: %{"summary" => summary, "kept_from_id" => 1}}
             ])

    {:ok, %{items: seeded}} = Daemon.scan_entries(sid, "1", %{}, ctx.daemon_opts)
    checkpoint = Enum.find(seeded, &(&1.kind == "compaction"))
    details = "#entry-#{checkpoint.id}-details"
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{sid}/conversations/1")
    chat = chat_child(view)
    assert has_element?(chat, details <> " > summary", "Compacted")
    refute has_element?(chat, details <> "[open]")
    assert has_element?(chat, details <> " .compaction-body strong", "context")
    refute has_element?(chat, "#live-activity")

    chat |> element(details <> " .fork-btn") |> render_click()
    patch_path = assert_patch(view)
    fork_cid = patch_path |> String.split("/") |> List.last()
    assert fork_cid != "1"
    assert {:ok, %{items: items}} = Daemon.scan_entries(sid, fork_cid, %{}, ctx.daemon_opts)
    assert Enum.any?(items, &(&1.kind == "compaction" and &1.data["summary"] == summary))
    assert has_element?(chat, details <> " > summary", "Compacted")

    {:ok, reopened, _} = live(conn, patch_path)
    assert has_element?(reopened, details <> " .compaction-body strong", "context")
  end

  test "sidebar abbreviates input and output tokens at thousand and million boundaries", ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    {:ok, view, _} =
      live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{session.session_id}")

    for {{input, output, label}, seq} <-
          Enum.with_index(
            [
              {0, 999, "tokens: 0 in / 999 out"},
              {1_000, 1_999, "tokens: 1k in / 1k out"},
              {999_000, 999_999, "tokens: 999k in / 999k out"},
              {1_000_000, 2_999_999, "tokens: 1m in / 2m out"}
            ],
            2
          ) do
      json =
        JSON.encode!(%{
          seq: seq,
          appended_entries: [],
          doc_ops: %{
            usage: [["replace", %{"input_tokens" => input, "output_tokens" => output}]]
          }
        })

      send(view.pid, {:commit_frame, seq, json})
      assert has_element?(view, "#hdr-usage", label)
      assert has_element?(view, "#hdr-coverage", "Price/usage coverage unknown")
      assert has_element?(view, "#session-details", "current run unavailable")
    end
  end

  test "sidebar shows updated cumulative cost, cache and coverage after a usage frame", ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    {:ok, view, _} =
      live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{session.session_id}")

    usage = %{
      "input_tokens" => 10,
      "output_tokens" => 5,
      "cost" => 0.125,
      "priced_cost" => 0.1,
      "reported_cost" => 0.025,
      "usage_count" => 4,
      "unaccounted_attempt_count" => 0,
      "cache_read_known_count" => 3,
      "cache_write_known_count" => 2,
      "cache_read_tokens" => 8,
      "cache_write_tokens" => 3,
      "priced_count" => 1,
      "reported_count" => 2,
      "unknown_price_count" => 1,
      "missing_usage_count" => 0,
      "coverage_incomplete" => true
    }

    json = JSON.encode!(%{seq: 2, appended_entries: [], doc_ops: %{usage: [["replace", usage]]}})
    send(view.pid, {:commit_frame, 2, json})

    assert has_element?(
             view,
             "#hdr-cost",
             "$0.1000 model-priced estimate / $0.0250 provider-reported"
           )

    assert has_element?(view, "#hdr-cache", "8 read (3/4 known) / 3 write (2/4 known)")

    assert has_element?(
             view,
             "#hdr-coverage",
             "Incomplete accepted-response price/usage coverage"
           )
  end

  test "stock SessionLive does not render #session-metrics-chart without the turn_metrics extension",
       ctx do
    {:ok, %{session: session}} =
      Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

    sid = session.session_id
    server = {:via, Registry, {ctx.daemon_opts[:registry], {:session, sid}}}

    assert {:ok, %{seeded: 2}} =
             H.Session.Server.seed_entries(server, [
               %{kind: "user", created_at: 1_000, data: %{"content" => "Hello"}},
               %{
                 kind: "assistant",
                 created_at: 2_000,
                 data: %{
                   "content" => "World",
                   "usage" => %{"input_tokens" => 100, "output_tokens" => 50},
                   "duration_ms" => 1_000
                 }
               }
             ])

    {:ok, view, _html} = live(log_in_owner(ctx.conn, ctx.owner_token), "/sessions/#{sid}")
    refute has_element?(view, "#session-metrics-chart")
  end

  defp send_commit(view, seq, entries, live) do
    json =
      JSON.encode!(%{seq: seq, appended_entries: entries, doc_ops: %{live: [["replace", live]]}})

    send(view.pid, {:commit_frame, seq, json})
  end

  defp wait_until(fun, attempts \\ 50)
  defp wait_until(fun, 0), do: assert(fun.())

  defp wait_until(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end

  test "Agent settings dialog allows toggling Codex workspace credits when Codex is selected",
       ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: ["work"]})

    opts =
      ctx.daemon_opts
      |> Keyword.put(:accounts, accounts)
      |> Keyword.update!(:provider_config, fn cfg ->
        Map.put(cfg, :models, [
          %{id: "openai_codex:gpt-5.4", provider: "openai_codex", name: "GPT-5.4"}
        ])
      end)
      |> Keyword.put(:default_model, "openai_codex:gpt-5.4")

    Application.put_env(:harness_web, :daemon_opts, opts)
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}")

    view |> element("#session-agent-settings") |> render_click()
    assert has_element?(view, ~s(#session-codex-credits-btn[aria-checked="false"]), "Disabled")

    view |> element("#session-codex-credits-btn") |> render_click()
    assert has_element?(view, ~s(#session-codex-credits-btn[aria-checked="true"]), "Allowed")
    assert H.Accounts.codex_allow_credits(accounts) == true
  end

  test "surfaces running context with last user ask on tool-heavy sessions, and includes global loading bar",
       ctx do
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: ctx.projects_dir}, ctx.daemon_opts)
    sid = session.session_id
    server = {:via, Registry, {ctx.daemon_opts[:registry], {:session, sid}}}

    entries =
      [
        %{
          kind: "user",
          data: %{
            "content" => [%{"type" => "text", "text" => "Refactor the storage engine safely"}]
          }
        }
      ] ++
        Enum.flat_map(1..30, fn i ->
          call_id = "call-#{i}"

          [
            %{
              kind: "assistant",
              data: %{
                "content" => [],
                "tool_calls" => [%{"id" => call_id, "name" => "read", "arguments" => "{}"}]
              }
            },
            %{
              kind: "tool_result",
              data: %{
                "tool_call_id" => call_id,
                "name" => "read",
                "content" => "ok",
                "is_error" => false
              }
            }
          ]
        end)

    assert {:ok, %{seeded: 61}} = H.Session.Server.seed_entries(server, entries, 1)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, html} = live(conn, "/sessions/#{sid}")

    # Global navigation loading bar exists in root layout without the top-right pill
    assert html =~ ~s(id="app-loading-bar")
    refute html =~ ~s(app-loading-pill)

    # Even though the 50-entry window contains only tool calls, running context auto-appears in the full-width pane (and not duplicated in the sidebar)
    assert has_element?(
             view,
             "#running-context-pane:not([hidden])",
             "Refactor the storage engine safely"
           )

    assert has_element?(
             view,
             "#running-context-pane:not([hidden])",
             "30 tool steps since last message"
           )

    refute has_element?(view, "#sidebar-running-context")
    assert has_element?(view, ~s(#app-bar-title-toggle[aria-expanded="true"]))

    # Clicking the session title toggles the running context pane client-side without a server roundtrip
    assert has_element?(
             view,
             ~s(#app-bar-title-toggle[phx-click*="running-context-pane"][phx-click*="toggle_attr"])
           )

    assert has_element?(view, ~s(#running-context-pane[phx-mounted*="hidden"]))
  end

  test "sidebar Subsessions toggle excludes subsessions of archived sessions and includes worktree children of visible sessions",
       ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, tmp_root: tmp_root, daemon_opts: opts} =
      ctx

    worktree_dir = Path.join(tmp_root, "worktree-child")
    File.mkdir_p!(worktree_dir)

    {:ok, %{session: active_root}} =
      Daemon.create_session(%{"cwd" => cwd, "title" => "Active coordinator"}, opts)

    {:ok, %{session: active_child_wt}} =
      Daemon.create_session(
        %{
          "cwd" => worktree_dir,
          "title" => "Active worktree child",
          "role" => "subagent",
          "parent" => %{"session_id" => active_root.session_id, "conversation_id" => "1"}
        },
        opts
      )

    {:ok, %{session: archived_root}} =
      Daemon.create_session(%{"cwd" => cwd, "title" => "Archived coordinator"}, opts)

    {:ok, %{session: archived_roots_child}} =
      Daemon.create_session(
        %{
          "cwd" => cwd,
          "title" => "Orphaned child of archived parent",
          "role" => "subagent",
          "parent" => %{"session_id" => archived_root.session_id, "conversation_id" => "1"}
        },
        opts
      )

    {:ok, _} = Daemon.archive_session(archived_root.session_id, %{}, opts)

    conn = log_in_owner(conn, token)
    {:ok, view, _} = live(conn, "/sessions/#{active_root.session_id}")

    # Count should only include active_child_wt (1), NOT archived_roots_child
    assert has_element?(view, "#session-sidebar-subsessions-toggle", "1")

    view |> element("#session-sidebar-subsessions-toggle") |> render_click()

    assert has_element?(
             view,
             ~s(#session-sidebar-inbox-tree .inbox-subsession-list a[data-session-id="#{active_child_wt.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{archived_root.session_id}"])
           )

    refute has_element?(
             view,
             ~s(#session-sidebar-inbox-tree a[data-session-id="#{archived_roots_child.session_id}"])
           )
  end
end
