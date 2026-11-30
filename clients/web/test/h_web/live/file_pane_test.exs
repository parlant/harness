defmodule HWeb.FilePaneTest do
  use HWeb.ConnCase, async: false

  alias H.Daemon
  alias H.Daemon.Review
  alias HWeb.{FilePane, FilePane.Representations}

  defmodule StatefulCounterRepresentation do
    use HWeb, :live_component

    @behaviour HWeb.FilePane.Representation

    @impl true
    def id, do: "counter"
    @impl true
    def label, do: "Counter"
    @impl true
    def extensions, do: ~w(.txt)

    @impl true
    def update(assigns, socket) do
      {:ok, socket |> assign(assigns) |> assign_new(:count, fn -> 0 end)}
    end

    @impl true
    def handle_event("inc", _, socket) do
      {:noreply, update(socket, :count, &(&1 + 1))}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <div id={@id}>
        <span data-readonly={to_string(@context.readonly?)}>{@document.text}</span>
        <button type="button" phx-click="inc" phx-target={@myself}>Count: {@count}</button>
      </div>
      """
    end
  end

  defmodule InvalidIdRepresentation do
    def id, do: "source"
    def label, do: "Bad"
    def extensions, do: ~w(.txt)
  end

  defmodule InvalidExtRepresentation do
    def id, do: "bad_ext"
    def label, do: "Bad"
    def extensions, do: ~w(../evil)
  end

  defmodule HostLive do
    use HWeb, :live_view

    @impl true
    def mount(_params, %{"session_id" => sid, "path" => path} = session, socket) do
      {:ok,
       assign(socket,
         session_id: sid,
         path: path,
         source: Map.get(session, "source", "working"),
         readonly?: Map.get(session, "readonly?", true),
         heading?: Map.get(session, "heading?", false)
       )}
    end

    @impl true
    def handle_event("select", %{"path" => path}, socket) do
      {:noreply, assign(socket, path: path)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={FilePane}
        id="inline-file-pane"
        session_id={@session_id}
        path={@path}
        source={@source}
        readonly?={@readonly?}
      >
        <:heading :if={@heading?}>
          <span id="custom-heading">Inline heading</span>
        </:heading>
      </.live_component>
      """
    end
  end

  describe "HWeb.FilePane.Representations.for_path/2" do
    test "matches trusted registered modules by extension and rejects invalid contracts" do
      modules = [
        HWeb.FilePane.Markdown,
        StatefulCounterRepresentation,
        InvalidIdRepresentation,
        InvalidExtRepresentation,
        NonExistentModule
      ]

      assert [%{id: "markdown", label: "Markdown", module: HWeb.FilePane.Markdown}] =
               Representations.for_path("docs/README.MD", modules)

      assert [%{id: "counter", label: "Counter", module: StatefulCounterRepresentation}] =
               Representations.for_path("notes.txt", modules)

      assert [] = Representations.for_path("main.ex", modules)
    end

    test "accepts a stateful LiveComponent representation with bounded document and readonly context" do
      document = %{kind: :text, text: "hello", revision: Review.revision("hello")}
      context = %{path: "notes.txt", source: "working", readonly?: true}

      html =
        render_component(StatefulCounterRepresentation,
          id: "rep-counter",
          document: document,
          context: context
        )

      assert html =~ ~s(data-readonly="true")
      assert html =~ "hello"
      assert html =~ "Count: 0"
    end
  end

  describe "HWeb.FilePane embedded read-only usage" do
    test "renders heading slot, safe Markdown without workspace media fetch, and rejects edits/comments",
         ctx do
      %{conn: conn, projects_dir: cwd, daemon_opts: opts} = ctx

      md =
        "# Title\n\n<script>alert(1)</script>\n\n![local](workspace:secret.png)\n\n[ok](https://example.com)"

      File.write!(Path.join(cwd, "README.md"), md)
      File.write!(Path.join(cwd, "secret.png"), <<137, 80, 78, 71>>)
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)

      {:ok, view, html} =
        live_isolated(conn, HostLive,
          session: %{
            "session_id" => session.session_id,
            "path" => "README.md",
            "source" => "working",
            "readonly?" => true,
            "heading?" => true
          }
        )

      assert html =~ ~s(id="custom-heading")
      assert html =~ ~s(data-readonly="true")
      assert html =~ ~s(data-poll="false")
      assert html =~ ~s(data-review="wrap" aria-pressed="true")

      assert has_element?(
               view,
               ~s(button[phx-click="file_pane_representation"][phx-value-id="markdown"])
             )

      view
      |> element(~s(button[phx-click="file_pane_representation"][phx-value-id="markdown"]))
      |> render_click()

      rendered = render(view)
      assert rendered =~ "<h1>Title</h1>"
      assert rendered =~ "https://example.com"
      refute rendered =~ "<script>"
      refute rendered =~ "<img"
      assert rendered =~ "local"
      assert has_element?(view, ".file-pane-source[hidden]")

      view
      |> element("#inline-file-pane-editor")
      |> render_hook("file_pane_save", %{
        path: "README.md",
        revision: Review.revision(md),
        text: "changed\n"
      })

      assert_reply view, %{ok: false, error: "This file pane is read-only."}
      assert File.read!(Path.join(cwd, "README.md")) == md

      view
      |> element("#inline-file-pane-editor")
      |> render_hook("file_pane_comment", %{
        path: "README.md",
        note: "note",
        source: "working",
        action: "save",
        revision: Review.revision(md),
        range: [1, 1, 1, 3],
        request_id: "00000000-0000-0000-0000-000000000010"
      })

      assert_reply view, %{ok: false}

      view
      |> element(~s(button[phx-click="file_pane_representation"][phx-value-id="source"]))
      |> render_click()

      refute has_element?(view, ".file-pane-source[hidden]")
      refute has_element?(view, ".file-pane-representation")
    end

    test "shows a clear status instead of rendering oversized Markdown", ctx do
      %{conn: conn, projects_dir: cwd, daemon_opts: opts} = ctx
      File.write!(Path.join(cwd, "huge.md"), String.duplicate("a", 513 * 1024))
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)

      {:ok, view, _} =
        live_isolated(conn, HostLive,
          session: %{
            "session_id" => session.session_id,
            "path" => "huge.md",
            "source" => "working",
            "readonly?" => true
          }
        )

      view
      |> element(~s(button[phx-click="file_pane_representation"][phx-value-id="markdown"]))
      |> render_click()

      assert has_element?(
               view,
               ".file-pane-representation [role=status]",
               "This file is too large for a rich representation. Use paged Source view."
             )

      refute has_element?(view, ".file-pane-markdown")
    end

    test "handles stateful representation events, pinned historical sources, and clears view on path change",
         ctx do
      %{conn: conn, projects_dir: cwd, daemon_opts: opts} = ctx
      File.write!(Path.join(cwd, "README.md"), "# First\n")
      File.write!(Path.join(cwd, "notes.txt"), "plain text\n")
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)

      {:ok, view, _} =
        live_isolated(conn, HostLive,
          session: %{
            "session_id" => session.session_id,
            "path" => "README.md",
            "source" => "working",
            "readonly?" => true
          }
        )

      view
      |> element(~s(button[phx-click="file_pane_representation"][phx-value-id="markdown"]))
      |> render_click()

      assert has_element?(view, ".file-pane-markdown h1", "First")

      render_click(view, "select", %{"path" => "notes.txt"})
      refute has_element?(view, ".file-pane-representation")
      refute has_element?(view, ".file-pane-source[hidden]")
      assert has_element?(view, ~s(#inline-file-pane-editor[data-path="notes.txt"]))
    end

    test "renders pinned historical Markdown without leaking working-tree edits or workspace media",
         ctx do
      %{conn: conn, projects_dir: cwd, daemon_opts: opts} = ctx

      for args <- [
            ~w(init --quiet),
            ~w(config user.name Test),
            ~w(config user.email test@example.invalid)
          ] do
        assert {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true)
      end

      File.write!(Path.join(cwd, "doc.md"), "# Old\n\n![pic](workspace:shot.png)\n")
      assert {_, 0} = System.cmd("git", ~w(add .), cd: cwd, stderr_to_stdout: true)
      assert {_, 0} = System.cmd("git", ~w(commit -qm first), cd: cwd, stderr_to_stdout: true)
      {sha, 0} = System.cmd("git", ~w(rev-parse HEAD), cd: cwd, stderr_to_stdout: true)
      sha = String.trim(sha)

      File.write!(Path.join(cwd, "doc.md"), "# Working tree newer\n")
      File.write!(Path.join(cwd, "shot.png"), <<137, 80, 78, 71>>)
      {:ok, %{session: session}} = Daemon.create_session(%{cwd: cwd}, opts)

      {:ok, view, _} =
        live_isolated(conn, HostLive,
          session: %{
            "session_id" => session.session_id,
            "path" => "doc.md",
            "source" => sha,
            "readonly?" => true
          }
        )

      view
      |> element(~s(button[phx-click="file_pane_representation"][phx-value-id="markdown"]))
      |> render_click()

      rendered = render(view)
      assert rendered =~ "<h1>Old</h1>"
      refute rendered =~ "Working tree newer"
      refute rendered =~ "<img"
      assert rendered =~ "pic"
    end
  end
end
