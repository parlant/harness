defmodule HWeb.SessionLive.DirectoryPicker do
  @moduledoc """
  Directory recovery picker initialization, nearest-existing ancestor lookup,
  directory browsing, and fork-to-directory transitions for `HWeb.SessionLive`.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2]

  alias HWeb.{Backend, InboxFilter}
  alias HWeb.SessionLive.State

  @doc "Initializes directory recovery picker assigns from `session`'s nearest existing ancestor."
  @spec init_directory_picker(Phoenix.LiveView.Socket.t(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def init_directory_picker(socket, nil), do: socket

  def init_directory_picker(socket, session) when is_map(session) do
    env_id = Map.get(session, :env_id) || "host"
    cwd = Map.get(session, :cwd) || ""

    case browse_nearest_existing(env_id, cwd) do
      {:ok, view} ->
        assign(socket,
          picker_env_id: view.env_id,
          picker_path: view.path,
          picker_parent_path: view.parent_path,
          picker_dirs: view.directories,
          picker_error: nil
        )

      {:error, reason} ->
        assign(socket,
          picker_env_id: env_id,
          picker_path: "",
          picker_parent_path: nil,
          picker_dirs: [],
          picker_error: State.format_error(reason)
        )
    end
  end

  @doc "Browses `path` inside `env_id` and updates the directory recovery picker assigns."
  @spec browse_picker(Phoenix.LiveView.Socket.t(), String.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def browse_picker(socket, env_id, path) do
    query =
      case non_empty(path) do
        nil -> %{"env_id" => env_id}
        clean -> %{"env_id" => env_id, "path" => clean}
      end

    case Backend.browse_workspace(query) do
      {:ok, view} ->
        assign(socket,
          picker_env_id: view.env_id,
          picker_path: view.path,
          picker_parent_path: view.parent_path,
          picker_dirs: view.directories,
          picker_error: nil
        )

      {:error, reason} ->
        assign(socket, :picker_error, State.format_error(reason))
    end
  end

  @doc "Forks the current session conversation into the selected picker directory."
  @spec fork_to_directory(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def fork_to_directory(socket, params) when is_map(params) do
    cwd = non_empty(params["cwd"]) || non_empty(socket.assigns.picker_path)

    if is_nil(cwd) do
      {:noreply, assign(socket, :picker_error, "Select an existing directory first.")}
    else
      fork_params = %{
        "cwd" => cwd,
        "env_id" => socket.assigns.picker_env_id,
        "conversation_id" => socket.assigns.conversation_id
      }

      case Backend.fork_session(socket.assigns.session_id, fork_params) do
        {:ok, %{session: new_session}} ->
          new_sid = new_session.session_id

          {:noreply,
           socket
           |> State.unsubscribe_current()
           |> push_navigate(to: InboxFilter.session_path(new_sid, socket.assigns.inbox_filter))}

        {:error, reason} ->
          {:noreply, assign(socket, :picker_error, State.format_error(reason))}
      end
    end
  end

  @doc "Walks `cwd` and its ancestor directories until `Backend.browse_workspace/1` succeeds."
  @spec browse_nearest_existing(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def browse_nearest_existing(env_id, cwd) when is_binary(cwd) and cwd != "" do
    cwd
    |> ancestor_paths()
    |> Enum.reduce_while({:error, :not_found}, fn candidate, _acc ->
      case Backend.browse_workspace(%{"env_id" => env_id, "path" => candidate}) do
        {:ok, view} -> {:halt, {:ok, view}}
        {:error, _} -> {:cont, {:error, :not_found}}
      end
    end)
    |> case do
      {:ok, view} -> {:ok, view}
      {:error, _} -> Backend.browse_workspace(%{"env_id" => env_id})
    end
  end

  def browse_nearest_existing(env_id, _cwd) do
    Backend.browse_workspace(%{"env_id" => env_id})
  end

  @doc "Returns expanded `path` followed by each parent directory up to `/`."
  @spec ancestor_paths(String.t()) :: [String.t()]
  def ancestor_paths(path) when is_binary(path) do
    path
    |> Path.expand()
    |> collect_ancestors([])
  end

  defp collect_ancestors(path, acc) do
    parent = Path.dirname(path)

    if parent == path do
      Enum.reverse([path | acc])
    else
      collect_ancestors(parent, [path | acc])
    end
  end

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil
end
