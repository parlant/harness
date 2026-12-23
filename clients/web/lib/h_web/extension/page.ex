defmodule HWeb.Extension.Page do
  @moduledoc """
  Behaviour for owner-authenticated custom LiveView pages contributed by `:web`
  extensions at `/ext/:slug` and `/ext/:slug/*subpath`.

  `render/1` is required. `mount/3`, `handle_params/3`, `handle_event/3`, and
  `handle_info/2` are optional and follow standard `Phoenix.LiveView` return
  shapes when exported.
  """

  @callback mount(params :: map(), session :: map(), socket :: Phoenix.LiveView.Socket.t()) ::
              {:ok, Phoenix.LiveView.Socket.t()}
  @callback handle_params(
              params :: map(),
              uri :: String.t(),
              socket :: Phoenix.LiveView.Socket.t()
            ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  @callback handle_event(
              event :: String.t(),
              params :: map(),
              socket :: Phoenix.LiveView.Socket.t()
            ) ::
              {:noreply, Phoenix.LiveView.Socket.t()}
              | {:reply, map(), Phoenix.LiveView.Socket.t()}
  @callback handle_info(msg :: term(), socket :: Phoenix.LiveView.Socket.t()) ::
              {:noreply, Phoenix.LiveView.Socket.t()}
  @callback render(assigns :: map()) :: Phoenix.LiveView.Rendered.t()

  @optional_callbacks mount: 3, handle_params: 3, handle_event: 3, handle_info: 2
end
