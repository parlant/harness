defmodule HWeb.Router do
  @moduledoc """
  HTTP and LiveView router for `HWeb`, enforcing owner authentication across
  browser views, file previews, and account/provider configuration endpoints.
  """
  use HWeb, :router

  import HWeb.Auth, only: [require_authenticated_owner: 2]

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {HWeb.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :owner_auth do
    plug(:require_authenticated_owner)
  end

  scope "/", HWeb do
    pipe_through([:fetch_session, :owner_auth])
    get("/sessions/:session_id/review/file", ReviewFileController, :show)
  end

  scope "/", HWeb do
    pipe_through(:browser)

    get("/login", AuthController, :new)
    get("/login/link", AuthController, :link)
    post("/login", AuthController, :create)
    post("/logout", AuthController, :delete)
    delete("/logout", AuthController, :delete)
  end

  scope "/", HWeb do
    pipe_through([:browser, :owner_auth])

    post("/settings/providers", ProviderConfigController, :create)
    post("/settings/providers/remove", ProviderConfigController, :remove)
    post("/settings/accounts/keys", AccountKeyController, :create)
    post("/settings/accounts/keys/use", AccountKeyController, :use)
    post("/settings/accounts/keys/remove", AccountKeyController, :remove)

    live_session :owner, on_mount: [{HWeb.Auth, :require_owner}] do
      live("/", WorkbenchLive, :workbench)
      live("/workbench", WorkbenchLive, :workbench)
      live("/workbench/:workbench_id", WorkbenchLive, :workbench)
      live("/workbench/:workbench_id/panes/:pane_id", PaneLive, :show)
      live("/panes/:pane_id", PaneLive, :show)
      live("/workspaces", WorkspaceLive, :index)
      live("/inbox", InboxLive, :index)
      live("/settings", AccountsLive, :index)
      live("/settings/providers", ProviderEditLive, :new)
      live("/settings/providers/new", ProviderEditLive, :new)
      live("/settings/providers/:id/edit", ProviderEditLive, :edit)
      live("/settings/accounts", AccountsLive, :index)
      live("/sessions/:session_id/review", ReviewLive, :show)
      live("/sessions/:session_id/panes/:pane_id", PaneLive, :show)

      live(
        "/sessions/:session_id/conversations/:conversation_id/panes/:pane_id",
        PaneLive,
        :conversation
      )

      live("/sessions/:session_id", WorkbenchLive, :show)
      live("/sessions/:session_id/conversations/:conversation_id", WorkbenchLive, :conversation)
      live("/ext/:slug", ExtensionLive, :index)
      live("/ext/:slug/*subpath", ExtensionLive, :show)
    end
  end
end
