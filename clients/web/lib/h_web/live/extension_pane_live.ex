defmodule HWeb.ExtensionPaneLive do
  @moduledoc """
  Child LiveView host (`live_render/3`) for rendering `:web` extension pages
  (such as `Extensions.Analytics.Live`) interactively inside a dynamic workbench
  pane without exporting `handle_params/3`.
  """

  use HWeb, :live_view

  alias HWeb.Extensions

  @impl true
  def mount(:not_mounted_at_router, %{"slug" => slug} = session, socket) do
    pane_id = session["pane_id"] || slug

    case Extensions.find_page(slug) do
      {:ok, page} ->
        initial_params = %{"slug" => page.slug, "subpath" => []}

        socket =
          assign(socket,
            embedded_pane?: true,
            pane_id: pane_id,
            page_title: page[:title] || page.slug,
            __ext_page__: page,
            ext_slug: page.slug,
            ext_section: {:embedded_pane, page.slug},
            ext_subpath: []
          )

        case delegate_mount(page.module, initial_params, session, socket) do
          {:ok, mounted_socket} ->
            {:noreply, ready_socket} =
              delegate_handle_params(
                page.module,
                initial_params,
                "/ext/" <> page.slug,
                mounted_socket
              )

            {:ok, intercept_embedded_patch(ready_socket)}

          {:ok, mounted_socket, opts} ->
            {:noreply, ready_socket} =
              delegate_handle_params(
                page.module,
                initial_params,
                "/ext/" <> page.slug,
                mounted_socket
              )

            {:ok, intercept_embedded_patch(ready_socket), opts}
        end

      :error ->
        {:ok,
         assign(socket,
           embedded_pane?: true,
           pane_id: pane_id,
           page_title: "Extension not found",
           __ext_page__: nil,
           ext_slug: slug,
           ext_section: {:embedded_pane, slug},
           ext_subpath: []
         )}
    end
  end

  @impl true
  def handle_event(
        "ext_embedded_patch",
        %{"to" => to},
        %{assigns: %{__ext_page__: %{module: _mod}}} = socket
      )
      when is_binary(to) do
    {:noreply, handle_embedded_url(socket, to)}
  end

  @impl true
  def handle_event(event, params, %{assigns: %{__ext_page__: %{module: mod}}} = socket) do
    result =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_event, 3) do
        mod.handle_event(event, params, socket)
      else
        {:noreply, socket}
      end

    wrap_embedded_result(result)
  end

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info(msg, %{assigns: %{__ext_page__: %{module: mod}}} = socket) do
    result =
      if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_info, 2) do
        mod.handle_info(msg, socket)
      else
        {:noreply, socket}
      end

    wrap_embedded_result(result)
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(%{__ext_page__: %{module: mod}} = assigns) do
    assigns =
      assign(assigns,
        __embedded_dom_id__:
          "ext-embedded-" <> dom_safe_id(assigns.pane_id || assigns.ext_slug || "ext"),
        __delegated_content__: mod.render(assigns)
      )

    ~H"""
    <div id={@__embedded_dom_id__} class="wb-ext-embedded-root" phx-hook="WorkbenchExtensionPage">
      {@__delegated_content__}
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="wb-pane-empty">
      <p class="muted">Extension <code class="mono">{@ext_slug}</code> is not currently loaded.</p>
    </div>
    """
  end

  defp delegate_mount(mod, params, session, socket) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :mount, 3) do
      mod.mount(params, session, socket)
    else
      {:ok, socket}
    end
  end

  defp delegate_handle_params(mod, params, uri, socket) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :handle_params, 3) do
      mod.handle_params(params, uri, socket)
    else
      {:noreply, socket}
    end
  end

  defp wrap_embedded_result({:noreply, socket}), do: {:noreply, intercept_embedded_patch(socket)}

  defp wrap_embedded_result({:reply, payload, socket}),
    do: {:reply, payload, intercept_embedded_patch(socket)}

  defp wrap_embedded_result(other), do: other

  defp intercept_embedded_patch(%{redirected: {:live, :patch, %{to: to}}} = socket)
       when is_binary(to) do
    cleared = %{socket | redirected: nil}
    handle_embedded_url(cleared, to)
  end

  defp intercept_embedded_patch(socket), do: socket

  defp handle_embedded_url(%{assigns: %{__ext_page__: %{module: mod} = page}} = socket, to) do
    uri = URI.parse(to)
    query = URI.decode_query(uri.query || "")
    subpath = extract_ext_subpath(uri.path || "", page.slug)
    params = query |> Map.put("slug", page.slug) |> Map.put("subpath", subpath)

    socket =
      assign(socket,
        ext_slug: page.slug,
        ext_section: {:embedded_pane, page.slug},
        ext_subpath: subpath
      )

    {:noreply, next_socket} = delegate_handle_params(mod, params, to, socket)
    %{next_socket | redirected: nil}
  end

  defp handle_embedded_url(socket, _to), do: socket

  defp extract_ext_subpath(path, slug) do
    prefix = "/ext/" <> slug

    case String.trim_leading(path, prefix) do
      "" ->
        []

      "/" <> rest ->
        rest |> String.split("/", trim: true) |> Enum.map(&URI.decode/1)

      _ ->
        []
    end
  end

  defp dom_safe_id(id) when is_binary(id) do
    String.replace(id, ~r/[^a-zA-Z0-9_-]/, "-")
  end
end
