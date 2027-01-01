defmodule HWeb.PageTitleTest do
  use HWeb.ConnCase, async: false

  test "canonical titles put the brand last on HTTP and live navigation", ctx do
    conn = log_in_owner(ctx.conn, ctx.owner_token)

    for {path, title} <- [
          {"/", "Workbench"},
          {"/workbench", "Workbench"},
          {"/workspaces", "Workspaces"},
          {"/inbox", "Inbox"},
          {"/settings", "Settings"},
          {"/settings/accounts", "Settings"},
          {"/settings/providers/new", "New provider"},
          {"/ext/missing", "Extension not found"}
        ] do
      assert_title(get(conn, path), title <> " — H")
      {:ok, view, _} = live(conn, path)
      assert page_title(view) == title <> " — H"
    end

    assert_title(get(ctx.conn, "/login"), "Owner Sign In — H")
    assert_title(post(ctx.conn, "/login", %{token: "wrong"}), "Owner Sign In — H", 401)
  end

  test "session name leads titles and live renames update them safely", ctx do
    title = "Release <notes> & review"

    {:ok, %{session: session}} =
      H.Daemon.create_session(%{cwd: ctx.projects_dir, title: title}, ctx.daemon_opts)

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    path = "/sessions/#{session.session_id}/conversations/1"
    assert_title(get(conn, path), title <> " — H")
    {:ok, view, _} = live(conn, path)
    assert page_title(view) == title <> " — H"

    chat_child(view)
    |> form("#composer-form", %{content: "/name New session name"})
    |> render_submit()

    _ = :sys.get_state(view.pid)
    assert page_title(view) == "New session name"
    assert_title(get(conn, path), "New session name — H")

    File.write!(Path.join(ctx.projects_dir, "notes.md"), "# Notes")
    {:ok, review, _} = live(conn, "/sessions/#{session.session_id}/review")
    assert page_title(review) == "New session name — File review — H"
    render_click(review, "review_open", %{path: "notes.md"})
    url = assert_patch(review)
    assert page_title(review) == "New session name — notes.md — File review"
    assert_title(get(conn, url), "New session name — notes.md — File review — H")
  end

  test "unnamed sessions use the workspace name then session ID as fallback" do
    assert HWeb.PageTitle.session(%{title: nil, cwd: "/tmp/project"}, "sid") == "project"
    assert HWeb.PageTitle.session(nil, "sid") == "sid"
  end

  defp assert_title(conn, expected, status \\ 200) do
    title =
      conn
      |> html_response(status)
      |> LazyHTML.from_document()
      |> LazyHTML.query("title")
      |> LazyHTML.text()

    assert title == expected
  end
end
