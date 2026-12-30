defmodule HWeb.InspectorLive do
  @moduledoc "Sticky, owner-authenticated feedback surface independent of the routed LiveView."
  use Phoenix.LiveView, layout: false, log: false
  use HWeb, :verified_routes

  on_mount {HWeb.Auth, :require_owner}

  alias HWeb.{Backend, Inspector}

  @impl true
  def mount(_params, _session, socket) do
    if not is_nil(Application.get_env(:harness_web, :inspector_workspace)) do
      {:ok,
       assign(socket,
         session_id: Inspector.session_id(),
         seq: nil,
         recent: [],
         subscribed?: false
       )}
    else
      {:ok, redirect(socket, to: ~p"/")}
    end
  end

  @impl true
  def terminate(_reason, socket) do
    if socket.assigns[:subscribed?] == true do
      Backend.unsubscribe_conversation(
        socket.assigns.session_id,
        Inspector.root_conversation_id()
      )
    end

    :ok
  end

  @impl true
  def handle_event("watch", _params, socket), do: {:noreply, watch(socket)}

  @impl true
  def handle_event("unwatch", _params, socket), do: {:noreply, reset_watch(socket)}

  @impl true
  def handle_event("feedback", params, socket) do
    {reply, ok?} =
      case Inspector.submit(params) do
        {:ok, _receipt} ->
          {%{ok: true}, true}

        {:error, :invalid_image} ->
          {%{error: "Invalid or oversized screenshot."}, false}

        {:error, :invalid_feedback} ->
          {%{error: "Check the target and feedback (8 KB maximum)."}, false}

        {:error, _} ->
          {%{error: "Feedback not confirmed. Check the feedback session before retrying."}, false}
      end

    socket = if ok? and is_nil(socket.assigns.seq), do: watch(socket), else: socket
    {:reply, reply, socket}
  end

  @impl true
  def handle_info({:commit_frame, seq, json}, socket) do
    current = socket.assigns.seq

    if not is_nil(current) and seq > current do
      case Inspector.decode_commit_previews(json) do
        {:ok, ^current, previews} ->
          {:noreply, append_previews(socket, previews, seq)}

        _ ->
          {:noreply, watch(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  # The floating summary follows committed notes and replies, not token deltas.
  @impl true
  def handle_info({:ephemeral_frame, _}, socket), do: {:noreply, socket}

  defp watch(socket) do
    cid = Inspector.root_conversation_id()

    case Backend.subscribe_conversation(socket.assigns.session_id, cid, self(), nil) do
      {:ok, {:snapshot, seq, json}} ->
        case Inspector.decode_snapshot_previews(json) do
          {:ok, previews} ->
            socket
            |> assign(recent: [], subscribed?: true)
            |> append_previews(previews, seq)

          {:error, _} ->
            reset_watch(socket)
        end

      {:ok, {:replay, frames}} ->
        apply_replay_frames(assign(socket, subscribed?: true), frames)

      {:error, _} ->
        reset_watch(socket)
    end
  end

  defp apply_replay_frames(socket, frames) do
    Enum.reduce_while(frames, socket, fn {seq, json}, acc ->
      case Inspector.decode_commit_previews(json) do
        {:ok, _prev_seq, previews} ->
          {:cont, append_previews(acc, previews, seq)}

        {:error, _} ->
          {:halt, reset_watch(acc)}
      end
    end)
  end

  defp reset_watch(socket) do
    if socket.assigns[:subscribed?] == true do
      Backend.unsubscribe_conversation(
        socket.assigns.session_id,
        Inspector.root_conversation_id()
      )
    end

    assign(socket, seq: nil, recent: [], subscribed?: false)
  end

  defp append_previews(socket, [], seq) do
    assign(socket, :seq, seq)
  end

  defp append_previews(socket, previews, seq) when is_list(previews) do
    assign(socket, seq: seq, recent: Enum.take(socket.assigns.recent ++ previews, -3))
  end
end
