defmodule HWeb.Layouts do
  @moduledoc """
  Application and root HTML layouts for `HWeb`.
  """
  use HWeb, :html

  attr :conn, :any, required: true
  attr :page_title, :string, default: nil
  attr :inner_content, :any, required: true

  def root(assigns) do
    scripts = HWeb.Extensions.scripts()

    ext_scripts_json =
      if scripts == [] do
        nil
      else
        JSON.encode!(Enum.map(scripts, & &1.src))
      end

    assigns =
      assigns
      |> Map.put_new(:__changed__, nil)
      |> assign(
        style_nonce: assigns.conn.assigns[:style_nonce],
        ext_scripts_json: ext_scripts_json,
        ext_stylesheets: HWeb.Extensions.stylesheets()
      )

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover" />
        <meta name="csrf-token" content={get_csrf_token()} />
        <meta name="h-style-nonce" content={@style_nonce} />
        <meta :if={@ext_scripts_json} name="h-ext-scripts" content={@ext_scripts_json} />
        <.live_title default="Durable Agent Harness" suffix=" — H" phx-no-format>{@page_title}</.live_title>
        <link rel="stylesheet" href={~p"/assets/app.css"} />
        <link rel="stylesheet" href={~p"/assets/file-pane.css"} />
        <link :for={css <- @ext_stylesheets} rel="stylesheet" href={css.href} />
        <script defer src={~p"/assets/vendor/phoenix.min.js"}>
        </script>
        <script defer src={~p"/assets/vendor/phoenix_live_view.min.js"}>
        </script>
        <script type="module" src={~p"/assets/app.js"}>
        </script>
      </head>
      <body>
        <div
          id="app-loading-bar"
          class="app-loading-bar"
          role="progressbar"
          aria-label="Loading"
          hidden
        >
          <div class="app-loading-bar-track"></div>
        </div>
        {@inner_content}
      </body>
    </html>
    """
  end

  attr :flash, :map, required: true
  attr :inner_content, :any, required: true
  attr :authenticated_owner?, :boolean, default: false
  attr :inspector_enabled?, :boolean, default: false
  attr :socket, :any, default: nil

  def app(assigns) do
    ~H"""
    <div class="page-root">
      <.flash_group flash={@flash} />
      {@inner_content}
      <%= if @authenticated_owner? and not is_nil(@socket) and @inspector_enabled? do %>
        {live_render(@socket, HWeb.InspectorLive, id: "feedback-pane", sticky: true)}
      <% end %>
    </div>
    """
  end

  attr :id, :string, default: nil
  attr :hook, :string, default: nil
  attr :title, :string, required: true
  attr :section, :any, required: true
  attr :inbox_path, :string, default: nil
  attr :title_click, :any, default: nil
  attr :title_expanded, :any, default: nil
  attr :title_controls, :string, default: nil
  attr :title_hint, :string, default: nil
  slot :leading
  slot :before_title
  slot :after_title
  slot :actions
  slot :menu_actions

  def app_bar(assigns) do
    assigns =
      assign(assigns,
        ext_nav_items: HWeb.Extensions.nav_items(),
        inspector_enabled?: not is_nil(Application.get_env(:harness_web, :inspector_workspace))
      )

    ~H"""
    <header
      id={@id}
      phx-hook={@hook}
      class={["app-bar", @section == :session && "app-bar-centered"]}
    >
      <button
        id="app-menu-button"
        type="button"
        class="bar-button app-menu-button"
        popovertarget="app-menu"
        aria-label="Main menu"
        title="Main menu"
      >
        <.icon name={:menu} />
      </button>
      {render_slot(@leading)}
      <div class="app-bar-heading">
        {render_slot(@before_title)}
        <h1 class="app-bar-title" title={@title_hint || @title}>
          <button
            :if={@title_click}
            id="app-bar-title-toggle"
            type="button"
            class="app-bar-title-button"
            phx-click={@title_click}
            aria-expanded={if(is_boolean(@title_expanded), do: to_string(@title_expanded))}
            aria-controls={@title_controls}
            phx-mounted={JS.ignore_attributes(["aria-expanded"])}
          >
            <span class="app-bar-title-text">{@title}</span>
          </button>
          <span :if={is_nil(@title_click)}>{@title}</span>
        </h1>
        {render_slot(@after_title)}
      </div>
      <div :if={@actions != []} class="app-bar-actions">{render_slot(@actions)}</div>

      <nav id="app-menu" class="app-menu" popover aria-label="Main navigation">
        <.link
          navigate={@inbox_path || ~p"/inbox"}
          aria-current={if(@section == :inbox, do: "page")}
        >
          Inbox
        </.link>
        <.link navigate={~p"/workspaces"} aria-current={if(@section == :workspaces, do: "page")}>
          Workspaces
        </.link>
        <.link
          navigate={~p"/settings"}
          aria-current={if(@section in [:settings, :accounts, :providers], do: "page")}
        >
          Settings
        </.link>
        <.link
          :for={item <- @ext_nav_items}
          navigate={item.path}
          aria-current={if(@section == item.section, do: "page")}
        >
          {item.label}
        </.link>
        <div :if={@menu_actions != []} class="app-menu-group">{render_slot(@menu_actions)}</div>
        <div class="app-menu-group">
          <button :if={@inspector_enabled?} type="button" data-open-inspector>Inspect UI</button>
          <form id="app-logout-form" action={~p"/logout"} method="post">
            <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
            <button id="app-logout-submit" type="submit">Sign out</button>
          </form>
        </div>
      </nav>
    </header>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :side, :boolean, default: false
  attr :wide, :boolean, default: false
  slot :inner_block, required: true

  def panel(assigns) do
    ~H"""
    <dialog
      id={@id}
      class={["app-panel", @side && "app-panel-side", @wide && "app-panel-wide"]}
      aria-labelledby={@id <> "-title"}
      phx-mounted={JS.ignore_attributes("open")}
    >
      <div class="app-panel-content">
        <header class="app-panel-header">
          <h2 id={@id <> "-title"} tabindex="-1" autofocus>{@title}</h2>
          <button type="button" class="bar-button" data-close-panel aria-label="Close" title="Close">
            <.icon name={:x} />
          </button>
        </header>
        {render_slot(@inner_block)}
      </div>
    </dialog>
    """
  end
end
