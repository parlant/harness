defmodule HWeb.AgentSettingsTest do
  use HWeb.ConnCase, async: false

  alias H.{Catalog, Daemon}
  alias H.Provider.Fake

  describe "filtered empty Inbox folder new session" do
    test "shows filtered existing workspace even when no sessions match and opens shared dialog",
         ctx do
      repo_dir = Path.join(ctx.projects_dir, "empty-filter-repo") |> Path.expand()
      File.mkdir_p!(repo_dir)
      File.write!(Path.join(repo_dir, "AGENTS.md"), "# Repo Rules\n")

      # Seed an archived session so the folder is empty under default "inbox" mode.
      catalog = Keyword.fetch!(ctx.daemon_opts, :catalog)

      {:ok, _} =
        Catalog.put_session(catalog, %{
          session_id: "archived-one",
          cwd: repo_dir,
          archived: true
        })

      conn = log_in_owner(ctx.conn, ctx.owner_token)
      {:ok, view, _} = live(conn, ~p"/inbox?#{%{cwd: repo_dir}}")

      assert has_element?(
               view,
               ~s([data-workspace-root="#{repo_dir}"] button[phx-click="new_session"])
             )

      assert has_element?(view, ~s([data-workspace-root="#{repo_dir}"] .inbox-empty))

      # Open dialog without creating any session or calling provider
      view
      |> element(~s([data-workspace-root="#{repo_dir}"] button[phx-click="new_session"]))
      |> render_click()

      assert_push_event(view, "open_panel", %{id: "inbox-new-session"})
      assert has_element?(view, "#inbox-new-session-directory", repo_dir)
      assert has_element?(view, ~s(#inbox-new-session [role="tab"]), "AGENTS.md")
      assert Fake.requests(ctx.fake) == []

      # Edit and save AGENTS.md independently from session creation
      view
      |> element(~s(#inbox-new-session [role="tab"][phx-value-tab="agents"]))
      |> render_click()

      view
      |> form("#inbox-new-session-agents-form", %{text: "# Updated Repo Rules\n"})
      |> render_submit()

      assert File.read!(Path.join(repo_dir, "AGENTS.md")) == "# Updated Repo Rules\n"
      assert Fake.requests(ctx.fake) == []

      # Quick default submit omits explicit agent overrides so daemon default applies
      view
      |> element(~s(#inbox-new-session [role="tab"][phx-value-tab="agent"]))
      |> render_click()

      {:error, {:live_redirect, %{to: to_path}}} =
        view |> form("#inbox-start-session-form", %{}) |> render_submit()

      assert to_path =~ ~r"^/sessions/empty-filter-repo-[0-9a-f]+\?.*from=inbox"
      assert Fake.requests(ctx.fake) == []
    end

    test "filtered existing folder with zero sessions at all also allows starting a session",
         ctx do
      fresh_dir = Path.join(ctx.projects_dir, "brand-new-dir") |> Path.expand()
      File.mkdir_p!(fresh_dir)

      conn = log_in_owner(ctx.conn, ctx.owner_token)
      {:ok, view, _} = live(conn, ~p"/inbox?#{%{cwd: fresh_dir}}")

      assert has_element?(
               view,
               ~s([data-workspace-root="#{fresh_dir}"] button[phx-click="new_session"])
             )

      refute has_element?(view, ~s(#inbox-new-session))
    end
  end

  describe "WorkspaceLive and SessionLive tabbed Agent settings" do
    test "WorkspaceLive creation dialog supports provider->model->thinking and omits agent when untouched",
         ctx do
      models = [
        %{id: "alt:alpha", provider: "alt", provider_name: "Alt Provider", name: "Alpha"},
        %{id: "fake:coder", provider: "fake", provider_name: "Fake", name: "Coder"}
      ]

      opts =
        ctx.daemon_opts
        |> Keyword.put(:default_model, "fake:coder")
        |> Keyword.update!(:provider_config, &Map.put(&1, :models, models))

      Application.put_env(:harness_web, :daemon_opts, opts)

      dir = Path.join(ctx.projects_dir, "ws-defaults") |> Path.expand()
      File.mkdir_p!(dir)

      conn = log_in_owner(ctx.conn, ctx.owner_token)
      {:ok, view, _} = live(conn, "/workspaces")
      render_async(view, 2_000)

      view
      |> element(~s([popover] button[phx-click="prepare_session"][phx-value-cwd="#{dir}"]))
      |> render_click()

      assert_push_event(view, "open_panel", %{id: "workspace-new-session"})
      # No AGENTS.md exists, so no AGENTS.md tab
      refute has_element?(view, ~s(#workspace-new-session [role="tab"][phx-value-tab="agents"]))

      # Untouched quick create preserves daemon default ("fake:coder"), not catalog first ("alt:alpha")
      {:error, {:live_redirect, %{to: to_path}}} =
        view |> form("#start-session-form", %{}) |> render_submit()

      sid = String.replace_prefix(to_path, "/sessions/", "")
      assert {:ok, %{items: _}} = Daemon.scan_entries(sid, 1, %{}, opts)
      {:ok, session_view, _} = live(conn, to_path)
      assert has_element?(session_view, "#session-agent .session-agent-summary strong", "Coder")
      assert Fake.requests(ctx.fake) == []
    end

    test "SessionLive agent settings exposes Agent, Approvals, Run budget, and AGENTS.md tabs",
         ctx do
      File.write!(Path.join(ctx.projects_dir, "AGENTS.md"), "# Session Rules\n")

      {:ok, %{session: session}} =
        Daemon.create_session(%{"cwd" => ctx.projects_dir}, ctx.daemon_opts)

      conn = log_in_owner(ctx.conn, ctx.owner_token)
      {:ok, view, _} = live(conn, "/sessions/#{session.session_id}")

      view |> element("#session-agent-settings") |> render_click()
      assert has_element?(view, "#wb-pane-agent-options[data-pane-kind=agent_settings]")
      assert has_element?(view, "#wb-pane-agent-options #agent-options")

      assert has_element?(view, ~s(#agent-options [role="tab"][phx-value-tab="agent"]))
      assert has_element?(view, ~s(#agent-options [role="tab"][phx-value-tab="policy"]))
      assert has_element?(view, ~s(#agent-options [role="tab"][phx-value-tab="budget"]))
      assert has_element?(view, ~s(#agent-options [role="tab"][phx-value-tab="agents"]))

      view
      |> element(~s(#agent-options [role="tab"][phx-value-tab="agents"]))
      |> render_click()

      view
      |> form("#session-agent-agents-form", %{text: "# Session Rules v2\n"})
      |> render_submit()

      assert File.read!(Path.join(ctx.projects_dir, "AGENTS.md")) == "# Session Rules v2\n"
      assert Fake.requests(ctx.fake) == []
    end
  end
end
