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
        ext_stylesheets: HWeb.Extensions.stylesheets(),
        app_css_href: static_href(~p"/assets/app.css", "app.css"),
        file_pane_css_href: static_href(~p"/assets/file-pane.css", "file-pane.css")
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
        <link rel="stylesheet" href={@app_css_href} />
        <link rel="stylesheet" href={@file_pane_css_href} />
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
  attr :workspace, :map, default: nil
  attr :workspace_presets, :map, default: nil
  attr :extension_panes, :list, default: nil
  attr :session_id, :string, default: nil
  attr :conversation_id, :string, default: nil
  slot :leading
  slot :before_title
  slot :after_title
  slot :actions
  slot :menu_actions

  def app_bar(assigns) do
    session_workbench_menu? =
      assigns.section == :session and is_map(assigns.workspace) and
        is_map(assigns.workspace_presets) and is_binary(assigns.session_id) and
        is_binary(assigns.conversation_id)

    assigns =
      assign(assigns,
        session_workbench_menu?: session_workbench_menu?,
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

      <nav
        id="app-menu"
        class={["app-menu", @session_workbench_menu? && "wb-layout-menu"]}
        popover
        aria-label="Main navigation"
      >
        <%= if @session_workbench_menu? do %>
          <HWeb.DynamicWorkbench.Menu.workbench_sections
            session_id={@session_id}
            conversation_id={@conversation_id}
            workspace={@workspace}
            workspace_presets={@workspace_presets}
            extension_panes={@extension_panes}
          />
          <div :if={@menu_actions != []} class="app-menu-group">{render_slot(@menu_actions)}</div>
          <div class="app-menu-group">
            <.link navigate={@inbox_path || ~p"/inbox"}>
              <.icon name={:inbox} class="icon-xs app-menu-icon" />
              <span>Inbox</span>
            </.link>
            <.link navigate={~p"/settings"}>
              <.icon name={:settings} class="icon-xs app-menu-icon" />
              <span>Settings</span>
            </.link>
            <button :if={@inspector_enabled?} type="button" data-open-inspector>
              <.icon name={:scan} class="icon-xs app-menu-icon" />
              <span>Inspect UI</span>
            </button>
            <form id="app-logout-form" action={~p"/logout"} method="post">
              <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
              <button id="app-logout-submit" type="submit">
                <.icon name={:log_out} class="icon-xs app-menu-icon" />
                <span>Sign out</span>
              </button>
            </form>
          </div>
        <% else %>
          <.link
            navigate={@inbox_path || ~p"/inbox"}
            aria-current={if(@section == :inbox, do: "page")}
          >
            <.icon name={:inbox} class="icon-xs app-menu-icon" />
            <span>Inbox</span>
          </.link>
          <.link navigate={~p"/workspaces"} aria-current={if(@section == :workspaces, do: "page")}>
            <.icon name={:folders} class="icon-xs app-menu-icon" />
            <span>Workspaces</span>
          </.link>
          <.link
            navigate={~p"/settings"}
            aria-current={if(@section in [:settings, :accounts, :providers], do: "page")}
          >
            <.icon name={:settings} class="icon-xs app-menu-icon" />
            <span>Settings</span>
          </.link>
          <.link
            :for={item <- @ext_nav_items}
            navigate={item.path}
            aria-current={if(@section == item.section, do: "page")}
          >
            <.icon name={ext_nav_icon(item)} class="icon-xs app-menu-icon" />
            <span>{item.label}</span>
          </.link>
          <div :if={@menu_actions != []} class="app-menu-group">{render_slot(@menu_actions)}</div>
          <div class="app-menu-group">
            <button :if={@inspector_enabled?} type="button" data-open-inspector>
              <.icon name={:scan} class="icon-xs app-menu-icon" />
              <span>Inspect UI</span>
            </button>
            <form id="app-logout-form" action={~p"/logout"} method="post">
              <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
              <button id="app-logout-submit" type="submit">
                <.icon name={:log_out} class="icon-xs app-menu-icon" />
                <span>Sign out</span>
              </button>
            </form>
          </div>
        <% end %>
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

  defp ext_nav_icon(%{id: "analytics"}), do: :bar_chart_3
  defp ext_nav_icon(_), do: :puzzle

  defp static_href(path, filename) do
    full_path = Application.app_dir(:harness_web, Path.join(["priv", "static", filename]))

    case File.stat(full_path, time: :posix) do
      {:ok, %{mtime: mtime, size: size}} -> "#{path}?v=#{mtime}-#{size}"
      _ -> path
    end
  end
end
