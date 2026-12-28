defmodule HWeb.ReviewLiveTest do
  use HWeb.ConnCase, async: false

  alias H.{Daemon, WorkspaceLease}
  alias H.Daemon.Review

  describe "workspace and session navigation" do
    test "reuses its own empty session for concurrent opens and replaces it after a comment",
         ctx do
      %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
      File.write!(Path.join(cwd, "notes.txt"), "abc\n")
      {:ok, %{session: ordinary}} = Daemon.create_session(%{cwd: cwd}, opts)

      [sid] =
        1..4
        |> Task.async_stream(fn _ ->
          {:ok, %{session: s}} = Daemon.open_workspace_review(%{cwd: cwd}, opts)
          s.session_id
        end)
        |> Enum.map(fn {:ok, sid} -> sid end)
        |> Enum.uniq()

      refute sid == ordinary.session_id
      conn = log_in_owner(conn, token)
      {:ok, workspace, _} = live(conn, "/workspaces")
      render_async(workspace, 2_000)

      assert {:error, {:live_redirect, %{to: "/sessions/" <> ^sid <> "/review"}}} =
               workspace |> element("#review-current-workspace-btn") |> render_click()

      {:ok, view, html} = live(conn, "/sessions/#{sid}/review")
      assert html =~ ~s(id="review-files")
      refute html =~ ~s(id="review-changes")
      render_click(view, "review_open", %{path: "notes.txt"})

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_comment", comment("notes.txt", "abc\n"))

      assert_reply view, %{ok: true}

      {:ok, %{session: next}} = Daemon.open_workspace_review(%{cwd: cwd}, opts)
      refute sid == next.session_id

      assert {:ok, %{session: %{session_id: next_id}}} =
               Daemon.open_workspace_review(%{cwd: cwd}, opts)

      assert next_id == next.session_id

      {:ok, _view, html} = live(conn, "/inbox?filter=all")
      assert html =~ ~s(href="/sessions/#{sid}/review?)
      {:ok, view, _} = live(conn, "/sessions/#{sid}")
      assert has_element?(view, "#session-review-link")
    end

    test "selects the requested branch, validates UTF-16 offsets and records a note without a run",
         ctx do
      %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
      text = "abc\r\na😀bc\r\n"
      File.write!(Path.join(cwd, "notes.txt"), text)
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
      sid = session.session_id

      {:ok, %{status: "done"}} =
        Daemon.execute_command(
          sid,
          %{
            version: 1,
            conversation_id: 1,
            request_id: "original",
            command: "submit",
            args: %{type: "write", content: "Original message"}
          },
          opts
        )

      {:ok, %{items: [%{id: entry}]}} = Daemon.scan_entries(sid, 1, %{}, opts)

      {:ok, %{conversation_id: cid}} =
        Daemon.execute_command(
          sid,
          %{
            version: 1,
            conversation_id: 1,
            request_id: "fork-review",
            command: "fork",
            args: %{at_entry_id: entry}
          },
          opts
        )

      conn = log_in_owner(conn, token)

      {:ok, view, _} =
        live(conn, "/sessions/#{sid}/review?conversation=#{cid}&from=inbox&tag=review")

      assert has_element?(
               view,
               ~s(#review-session-link[href^="/sessions/#{sid}/conversations/#{cid}?"])
             )

      render_click(view, "review_open", %{path: "notes.txt"})

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_comment", %{comment("notes.txt", text) | range: [2, 3, 2, 4]})

      assert_reply view, %{ok: false}
      payload = %{comment("notes.txt", text) | range: [2, 2, 2, 4]}

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_comment", payload)

      assert_reply view, %{ok: true}

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_comment", payload)

      assert_reply view, %{ok: true}

      assert {:ok,
              %{
                items: [%{kind: "user", data: %{"content" => [%{"text" => note}]}}, %{id: ^entry}]
              }} =
               Daemon.scan_entries(sid, cid, %{}, opts)

      assert note =~ "notes.txt:2:2–2:4 (working"
      assert note =~ "Selected text:\n😀"
      assert {:ok, %{items: [%{id: ^entry}]}} = Daemon.scan_entries(sid, 1, %{}, opts)
      assert {:ok, %{tasks: []}} = Daemon.get_session_detail(sid, opts)

      File.write!(Path.join(cwd, "notes.txt"), "different")

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_comment", %{
        payload
        | request_id: "00000000-0000-0000-0000-000000000002"
      })

      assert_reply view, %{ok: false, code: "file_changed"}
    end
  end

  test "expands siblings and paginates one branch without moving the file selection", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx

    for path <- ["root.txt", "src/deep/nested.txt", "docs/guide.txt"] do
      full = Path.join(cwd, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, path)
    end

    for n <- 100..300, do: File.write!(Path.join(cwd, "docs/#{n}.txt"), "page")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    {:ok, view, _} = live(log_in_owner(conn, token), "/sessions/#{session.session_id}/review")

    src = ~s(button[phx-value-dir="src"])
    deep = ~s(button[phx-value-dir="src/deep"])
    docs = ~s(button[phx-value-dir="docs"])
    root = ~s(button[phx-value-path="root.txt"])
    nested = ~s(button[phx-value-path="src/deep/nested.txt"])
    guide = ~s(button[phx-value-path="docs/guide.txt"])
    assert has_element?(view, src <> ~s([aria-expanded="false"]))
    refute has_element?(view, deep)
    view |> element(src) |> render_click()
    view |> element(deep) |> render_click()
    view |> element(docs) |> render_click()

    view
    |> element(
      ~s(button[phx-click="review_page"][phx-value-dir="docs"][phx-value-direction="next"])
    )
    |> render_click()

    assert has_element?(view, guide)
    assert has_element?(view, root)
    assert has_element?(view, nested)
    send(view.pid, :review_refresh)
    assert has_element?(view, nested)
    view |> element(nested) |> render_click()
    view |> element(src) |> render_click()
    refute has_element?(view, nested)
    assert has_element?(view, guide)
    assert has_element?(view, ~s(#review-file-pane-editor[data-path="src/deep/nested.txt"]))
    view |> element(src) |> render_click()
    assert has_element?(view, deep <> ~s([aria-expanded="false"]))
  end

  test "reviews a pinned historical commit and its parent without writing the working file",
       ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    git(cwd, ~w(init --quiet))
    File.mkdir_p!(Path.join(cwd, "src"))
    path = "src/notes.txt"
    File.write!(Path.join(cwd, path), "first\n")
    File.write!(Path.join(cwd, "removed.txt"), "removed in the second commit\n")
    git(cwd, ~w(add .))
    git(cwd, ~w(commit -qm initial))
    parent = git(cwd, ~w(rev-parse HEAD))
    File.write!(Path.join(cwd, path), "second\n")
    File.rm!(Path.join(cwd, "removed.txt"))
    git(cwd, ~w(add -A))
    git(cwd, ["commit", "-qm", "Update notes"])
    hash = git(cwd, ~w(rev-parse HEAD))
    File.write!(Path.join(cwd, path), "third\n")
    git(cwd, ~w(add .))
    git(cwd, ~w(commit -qm latest))
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    sid = session.session_id
    {:ok, view, _} = live(log_in_owner(conn, token), "/sessions/#{sid}/review")
    view |> element(~s(button[phx-click="review_history"])) |> render_click()
    assert has_element?(view, ~s(#review-history button[phx-value-ref="#{hash}"]), "Update notes")
    view |> form("#review-commit-form", %{ref: "HEAD; echo bad"}) |> render_submit()
    assert has_element?(view, "[role=status]", "Enter a full or abbreviated commit hash.")
    view |> form("#review-commit-form", %{ref: String.slice(hash, 0, 10)}) |> render_submit()
    assert has_element?(view, "#review-selected-commit", "Read-only files")

    assert has_element?(
             view,
             ~s(#review-changes button[phx-value-path="removed.txt"][phx-value-deleted="true"])
           )

    view |> element(~s(#review-changes button[phx-value-path="#{path}"])) |> render_click()

    assert has_element?(
             view,
             ~s(#review-file-pane-editor[data-source="#{hash}"][data-alternate="#{parent}"])
           )

    view
    |> element("#review-file-pane-editor")
    |> render_hook("file_pane_save", %{
      path: path,
      revision: Review.revision("third\n"),
      text: "edited\n"
    })

    assert_reply view, %{ok: false, error: "Files from a commit are read-only."}
    assert File.read!(Path.join(cwd, path)) == "third\n"

    payload = comment(path, "second\n")

    view
    |> element("#review-file-pane-editor")
    |> render_hook("file_pane_comment", payload)

    assert_reply view, %{ok: false}

    view
    |> element("#review-file-pane-editor")
    |> render_hook("file_pane_comment", %{payload | source: hash})

    assert_reply view, %{ok: true}

    view
    |> element("#review-file-pane-editor")
    |> render_hook("file_pane_comment", %{
      comment(path, "first\n")
      | source: parent,
        request_id: "00000000-0000-0000-0000-000000000002"
    })

    assert_reply view, %{ok: true}

    assert {:ok,
            %{
              items: [
                %{data: %{"content" => [%{"text" => before}]}},
                %{data: %{"content" => [%{"text" => after_text}]}}
              ]
            }} =
             Daemon.scan_entries(sid, 1, %{}, opts)

    assert before =~ "#{parent}, sha256"
    assert before =~ "parent of #{hash}"
    assert before =~ "Selected text:\nfir"
    assert after_text =~ "#{hash}, sha256"
    assert after_text =~ "Selected text:\nsec"
    assert {:ok, %{tasks: []}} = Daemon.get_session_detail(sid, opts)

    view |> element(~s(button[phx-value-tab="files"])) |> render_click()
    view |> element(~s(button[phx-value-dir="src"])) |> render_click()
    assert has_element?(view, ~s(#review-files button[phx-value-path="#{path}"]))
    refute has_element?(view, ~s(#review-files button[phx-value-path="removed.txt"]))
    view |> element(~s(button[phx-click="review_working"])) |> render_click()
    refute has_element?(view, "#review-selected-commit")
    assert has_element?(view, "#review-files")
    view |> element(~s(button[phx-value-tab="changes"])) |> render_click()
    assert has_element?(view, "#review-changes", "No git changes.")
  end

  test "reload restores the worktree file, expanded folders and directory page", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    File.mkdir_p!(Path.join(cwd, "docs/deep"))
    File.write!(Path.join(cwd, "docs/deep/guide.md"), "# Guide")
    for n <- 100..300, do: File.write!(Path.join(cwd, "docs/#{n}.txt"), "page")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    conn = log_in_owner(conn, token)
    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}/review")
    render_click(view, "review_dir", %{dir: "docs"})
    assert_patch(view)
    render_click(view, "review_page", %{dir: "docs", direction: "next"})
    assert_patch(view)
    render_click(view, "review_dir", %{dir: "docs/deep"})
    assert_patch(view)
    render_click(view, "review_open", %{path: "docs/deep/guide.md"})
    url = assert_patch(view)
    assert URI.decode_query(URI.parse(url).query)["path"] == "docs/deep/guide.md"
    {:ok, restored, _} = live(conn, url)

    assert has_element?(
             restored,
             ~s(#review-file-pane-editor[data-path="docs/deep/guide.md"][data-source="working"])
           )

    assert has_element?(restored, ~s(button[phx-value-dir="docs"][aria-expanded="true"]))
    assert has_element?(restored, ~s(button[phx-value-dir="docs/deep"][aria-expanded="true"]))
    assert has_element?(restored, ".review-pager", "Page 2")

    render_click(restored, "review_history")
    history_url = assert_patch(restored)
    {:ok, history, _} = live(conn, history_url)
    render_click(history, "review_working")
    assert_patch(history)
    assert has_element?(history, ~s(button[phx-value-dir="docs"][aria-expanded="true"]))
    assert has_element?(history, ".review-pager", "Page 2")

    {:ok, restored, _} = live(conn, url)
    render_click(restored, "review_dir", %{dir: "docs"})
    collapsed = assert_patch(restored)
    {:ok, collapsed_view, _} = live(conn, collapsed)
    assert has_element?(collapsed_view, ~s(button[phx-value-dir="docs"][aria-expanded="false"]))
    assert has_element?(collapsed_view, "#review-file-pane-editor")
  end

  test "deep links cap automatic folder expansion and oversized navigation keeps the previous cursor",
       ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    dir = Enum.map_join(1..10, "/", fn n -> String.duplicate("d", 55) <> to_string(n) end)
    path = dir <> "/guide.md"
    File.mkdir_p!(Path.join(cwd, dir))
    File.write!(Path.join(cwd, path), "# Guide")
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    conn = log_in_owner(conn, token)

    {:ok, view, _} =
      live(conn, "/sessions/#{session.session_id}/review?#{URI.encode_query(%{path: path})}")

    assert has_element?(view, "#review-file-pane-editor")
    render_click(view, "review_open", %{path: path})
    url = assert_patch(view)
    assert byte_size(url) < 7_500
    cursor = HWeb.ReviewNavigation.parse(URI.decode_query(URI.parse(url).query))
    assert HWeb.ReviewNavigation.fits?(cursor)
    assert map_size(cursor.dirs) < 11
    {:ok, restored, _} = live(conn, url)
    assert has_element?(restored, ~s(#review-file-pane-editor[data-path="#{path}"]))
    huge = Enum.map_join(1..20, "/", fn _ -> String.duplicate("é", 90) end) <> "/a.md"
    render_click(restored, "review_open", %{path: huge})
    assert has_element?(restored, "[role=status]", "This review address is too long")
    assert has_element?(restored, ~s(#review-file-pane-editor[data-path="#{path}"]))
  end

  test "poll-pruned folders are removed from the reload cursor", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    File.mkdir_p!(Path.join(cwd, "docs"))
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    conn = log_in_owner(conn, token)
    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}/review")
    render_click(view, "review_dir", %{dir: "docs"})
    assert_patch(view)
    File.rmdir!(Path.join(cwd, "docs"))
    send(view.pid, :review_refresh)
    url = assert_patch(view)
    assert JSON.decode!(URI.decode_query(URI.parse(url).query)["dirs"]) == %{"" => 0}
    File.mkdir_p!(Path.join(cwd, "docs"))
    {:ok, restored, _} = live(conn, url)
    assert has_element?(restored, ~s(button[phx-value-dir="docs"][aria-expanded="false"]))
  end

  test "reload pins the selected commit and deleted/changed-file context, not HEAD", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    git(cwd, ~w(init --quiet))
    File.write!(Path.join(cwd, "guide.md"), "# First")
    File.write!(Path.join(cwd, "removed.md"), "# Removed")
    git(cwd, ~w(add .))
    git(cwd, ~w(commit -qm initial))
    parent = git(cwd, ~w(rev-parse HEAD))
    File.write!(Path.join(cwd, "guide.md"), "# Second")
    File.rm!(Path.join(cwd, "removed.md"))
    git(cwd, ~w(add -A))
    git(cwd, ~w(commit -qm second))
    selected = git(cwd, ~w(rev-parse HEAD))
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    conn = log_in_owner(conn, token)
    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}/review")
    render_click(view, "review_history")
    history_url = assert_patch(view)
    {:ok, history, _} = live(conn, history_url)
    assert has_element?(history, "#review-history")
    render_click(view, "review_commit", %{ref: String.slice(selected, 0, 10)})
    assert_patch(view)
    render_click(view, "review_open", %{path: "guide.md", changed: "true"})
    url = assert_patch(view)
    assert URI.decode_query(URI.parse(url).query)["commit"] == selected
    File.write!(Path.join(cwd, "guide.md"), "# Third")
    git(cwd, ~w(add .))
    git(cwd, ~w(commit -qm third))
    {:ok, restored, _} = live(conn, url)
    assert has_element?(restored, "#review-changes")

    assert has_element?(
             restored,
             ~s(#review-file-pane-editor[data-source="#{selected}"][data-alternate="#{parent}"][data-changed="true"])
           )

    render_click(restored, "review_open", %{path: "removed.md", changed: "true", deleted: "true"})
    removed_url = assert_patch(restored)
    {:ok, removed, _} = live(conn, removed_url)

    assert has_element?(
             removed,
             ~s(#review-file-pane-editor[data-path="removed.md"][data-source="#{selected}"][data-deleted="true"])
           )

    for commit <- [String.duplicate("f", 40), "HEAD"] do
      {:ok, missing, _} =
        live(conn, "/sessions/#{session.session_id}/review?path=guide.md&commit=#{commit}")

      refute has_element?(missing, "#review-file-pane-editor")
      assert has_element?(missing, "[role=status]")
      send(missing.pid, :review_refresh)
      refute has_element?(missing, "#review-file-pane-editor")
      render_click(missing, "review_tab", %{tab: "changes"})
      failed_url = assert_patch(missing)
      assert URI.decode_query(URI.parse(failed_url).query)["path"] == "guide.md"
      refute has_element?(missing, "#review-file-pane-editor")
    end
  end

  test "unavailable pinned sources retain separate pinned and working folder cursors", ctx do
    %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
    git(cwd, ~w(init --quiet))
    File.mkdir_p!(Path.join(cwd, "working"))
    File.write!(Path.join(cwd, "working/guide.md"), "# Guide")
    git(cwd, ~w(add .))
    git(cwd, ~w(commit -qm initial))
    {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
    conn = log_in_owner(conn, token)

    query =
      URI.encode_query(%{
        commit: String.duplicate("f", 40),
        path: "pinned/guide.md",
        dirs: JSON.encode!(%{"" => 0, "pinned" => 2}),
        working_dirs: JSON.encode!(%{"" => 0, "working" => 0})
      })

    {:ok, view, _} = live(conn, "/sessions/#{session.session_id}/review?#{query}")
    render_click(view, "review_tab", %{tab: "changes"})
    patched = assert_patch(view)
    cursor = HWeb.ReviewNavigation.parse(URI.decode_query(URI.parse(patched).query))
    assert cursor.dirs == %{"" => 0, "pinned" => 2}
    assert cursor.working_dirs == %{"" => 0, "working" => 0}
    render_click(view, "review_history")
    assert_patch(view)
    render_click(view, "review_working")
    assert_patch(view)
    assert has_element?(view, ~s(button[phx-value-dir="working"][aria-expanded="true"]))
  end

  describe "review_save" do
    test "checks selection, current revision and workspace lease", ctx do
      %{conn: conn, owner_token: token, projects_dir: cwd, tmp_root: root, daemon_opts: opts} =
        ctx

      path = Path.join(cwd, "notes.txt")
      File.write!(path, "before\n")
      alias_cwd = Path.join(root, "alias")
      File.ln_s!(cwd, alias_cwd)
      {:ok, canonical} = H.ExecutionEnv.canonical_path(H.ExecutionEnv.Host.new(cwd), cwd)
      key = {"host", canonical}
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: alias_cwd}, opts)
      {:ok, view, _} = live(log_in_owner(conn, token), "/sessions/#{session.session_id}/review")
      render_click(view, "review_open", %{path: "notes.txt"})
      payload = %{path: "notes.txt", revision: Review.revision("before\n"), text: "edited\n"}

      assert :ok =
               WorkspaceLease.acquire(opts[:workspace_lease], key, {:agent, 1}, self())

      view |> element("#review-file-pane-editor") |> render_hook("file_pane_save", payload)

      assert_reply view, %{
        ok: false,
        error: "An agent is writing in this workspace. Try again when it is idle."
      }

      WorkspaceLease.release(opts[:workspace_lease], key, {:agent, 1})

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_save", %{payload | path: "other.txt"})

      assert_reply view, %{ok: false}
      File.write!(path, "changed by agent\n")
      view |> element("#review-file-pane-editor") |> render_hook("file_pane_save", payload)
      assert_reply view, %{ok: false, code: "file_changed"}
      assert File.read!(path) == "changed by agent\n"

      view
      |> element("#review-file-pane-editor")
      |> render_hook("file_pane_save", %{
        payload
        | revision: Review.revision("changed by agent\n")
      })

      assert_reply view, %{ok: true}
      assert File.read!(path) == "edited\n"
    end

    test "opens Files immediately in a Git repo, preserves expanded folders across Git changes/History, and deep-links ?path=",
         ctx do
      %{conn: conn, owner_token: token, projects_dir: cwd, daemon_opts: opts} = ctx
      git(cwd, ~w(init --quiet))
      File.mkdir_p!(Path.join(cwd, "docs/sub"))
      File.write!(Path.join(cwd, "docs/sub/guide.md"), "# Guide\n")
      git(cwd, ~w(add .))
      git(cwd, ~w(commit -qm initial))
      File.write!(Path.join(cwd, "docs/sub/guide.md"), "# Guide updated\n")

      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)
      conn = log_in_owner(conn, token)

      {:ok, view, html} = live(conn, "/sessions/#{session.session_id}/review")
      assert html =~ ~s(id="review-files")
      assert html =~ "Files"
      assert html =~ "Git changes"

      view |> element(~s(button[phx-value-dir="docs"])) |> render_click()
      view |> element(~s(button[phx-value-dir="docs/sub"])) |> render_click()
      assert has_element?(view, ~s(button[phx-value-path="docs/sub/guide.md"]))

      view |> element(~s(button[phx-value-tab="changes"])) |> render_click()
      assert has_element?(view, ~s(#review-changes button[phx-value-path="docs/sub/guide.md"]))

      view |> element(~s(button[phx-value-tab="files"])) |> render_click()
      assert has_element?(view, ~s(button[phx-value-path="docs/sub/guide.md"]))

      view |> element(~s(button[phx-click="review_history"])) |> render_click()
      assert has_element?(view, "#review-history")

      view |> element(~s(button[phx-click="review_working"])) |> render_click()
      assert has_element?(view, ~s(button[phx-value-path="docs/sub/guide.md"]))

      {:ok, deep, _} =
        live(conn, "/sessions/#{session.session_id}/review?path=docs/sub/guide.md")

      assert has_element?(deep, ~s(#review-file-pane-editor[data-path="docs/sub/guide.md"]))
      assert has_element?(deep, ~s(#review-file-pane-editor[data-source="working"]))
      assert has_element?(deep, ~s(button[phx-value-dir="docs"][aria-expanded="true"]))
      assert has_element?(deep, ~s(button[phx-value-dir="docs/sub"][aria-expanded="true"]))

      {:ok, invalid_path, _} =
        live(conn, "/sessions/#{session.session_id}/review?path=../escape.txt")

      refute has_element?(invalid_path, "#review-file-pane-editor")
    end
  end

  defp git(cwd, args) do
    assert {result, 0} =
             System.cmd(
               "git",
               [
                 "-c",
                 "core.hooksPath=/dev/null",
                 "-c",
                 "commit.gpgsign=false",
                 "-c",
                 "user.name=H Review Test",
                 "-c",
                 "user.email=test@example.invalid" | args
               ],
               cd: cwd,
               stderr_to_stdout: true,
               env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
             )

    String.trim(result)
  end

  defp comment(path, text) do
    %{
      path: path,
      note: "Could we simplify this?",
      source: "working",
      action: "save",
      revision: Review.revision(text),
      range: [1, 1, 1, 4],
      request_id: "00000000-0000-0000-0000-000000000001"
    }
  end
end
