defmodule HWeb.EmbeddedSessionLive do
  @moduledoc """
  Child LiveView (`live_render/3`) hosting a secondary session or conversation
  branch inside a dynamic workbench `"chat"` pane without exporting
  `handle_params/3`.
  """

  use HWeb, :live_view

  alias HWeb.SessionLive

  @impl true
  def mount(:not_mounted_at_router, session, socket) do
    SessionLive.mount_embedded(session, socket)
  end

  @impl true
  def terminate(reason, socket) do
    SessionLive.terminate(reason, socket)
  end

  @impl true
  def handle_info(msg, socket) do
    SessionLive.handle_info(msg, socket)
  end

  @impl true
  def handle_event(event, params, socket) do
    SessionLive.handle_event(event, params, socket)
  end

  @impl true
  def render(assigns) do
    SessionLive.render(assigns)
  end
end
