defmodule HWeb.SessionLive.DirectoryPicker do
  @moduledoc """
  Directory recovery picker state, nearest-existing ancestor lookup, directory
  browsing, and fork-to-directory transitions for `HWeb.SessionLive`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2]

  alias HWeb.{Backend, InboxFilter}
  alias HWeb.SessionLive.State

  @type t :: %__MODULE__{
          open?: boolean(),
          env_id: String.t(),
          path: String.t(),
          parent_path: String.t() | nil,
          dirs: [map()],
          error: String.t() | nil
        }

  defstruct open?: false,
            env_id: "host",
            path: "",
            parent_path: nil,
            dirs: [],
            error: nil

  @doc "Opens the archived-session fork directory picker and initializes its directory view."
  @spec open_fork_picker(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def open_fork_picker(socket) do
    %__MODULE__{} = picker = socket.assigns.picker

    socket
    |> assign(:picker, %__MODULE__{picker | open?: true})
    |> init_directory_picker(socket.assigns.session)
  end

  @doc "Closes the archived-session fork directory picker."
  @spec close_fork_picker(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close_fork_picker(socket) do
    %__MODULE__{} = picker = socket.assigns.picker
    assign(socket, :picker, %__MODULE__{picker | open?: false})
  end

  @doc "Initializes directory recovery picker state from `session`'s nearest existing ancestor."
  @spec init_directory_picker(Phoenix.LiveView.Socket.t(), map() | nil) ::
          Phoenix.LiveView.Socket.t()
  def init_directory_picker(socket, nil), do: socket

  def init_directory_picker(socket, session) when is_map(session) do
    open? = socket.assigns.picker.open?
    env_id = Map.get(session, :env_id) || "host"
    cwd = Map.get(session, :cwd) || ""

    picker =
      case browse_nearest_existing(env_id, cwd) do
        {:ok, view} ->
          %__MODULE__{
            open?: open?,
            env_id: view.env_id,
            path: view.path,
            parent_path: view.parent_path,
            dirs: view.directories,
            error: nil
          }

        {:error, reason} ->
          %__MODULE__{
            open?: open?,
            env_id: env_id,
            path: "",
            parent_path: nil,
            dirs: [],
            error: State.format_error(reason)
          }
      end

    assign(socket, :picker, picker)
  end

  @doc "Browses `path` inside `env_id` and updates `%DirectoryPicker{}` on the socket."
  @spec browse_picker(Phoenix.LiveView.Socket.t(), String.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def browse_picker(socket, env_id, path) do
    %__MODULE__{} = current_picker = socket.assigns.picker
    query = State.maybe_put(%{"env_id" => env_id}, "path", State.non_empty(path))

    case Backend.browse_workspace(query) do
      {:ok, view} ->
        picker = %__MODULE__{
          current_picker
          | env_id: view.env_id,
            path: view.path,
            parent_path: view.parent_path,
            dirs: view.directories,
            error: nil
        }

        assign(socket, :picker, picker)

      {:error, reason} ->
        assign(socket, :picker, %__MODULE__{
          current_picker
          | error: State.format_error(reason)
        })
    end
  end

  @doc "Forks the current session conversation into the selected picker directory."
  @spec fork_to_directory(Phoenix.LiveView.Socket.t(), map()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def fork_to_directory(socket, params) when is_map(params) do
    %__MODULE__{} = picker = socket.assigns.picker
    cwd = State.non_empty(params["cwd"]) || State.non_empty(picker.path)

    if is_nil(cwd) do
      {:noreply,
       assign(socket, :picker, %__MODULE__{picker | error: "Select an existing directory first."})}
    else
      fork_params = %{
        "cwd" => cwd,
        "env_id" => picker.env_id,
        "conversation_id" => socket.assigns.conversation_id
      }

      case Backend.fork_session(socket.assigns.session_id, fork_params) do
        {:ok, %{session: new_session}} ->
          new_sid = new_session.session_id

          if Map.get(socket.assigns, :embedded_pane?, false) do
            if is_pid(socket.parent_pid) do
              send(
                socket.parent_pid,
                {:workbench_open_session_pane,
                 %{session_id: new_sid, conversation_id: "1", position: "tab"}}
              )
            end

            {:noreply, close_fork_picker(socket)}
          else
            {:noreply,
             socket
             |> State.unsubscribe_current()
             |> push_navigate(to: InboxFilter.session_path(new_sid, socket.assigns.inbox_filter))}
          end

        {:error, reason} ->
          {:noreply,
           assign(socket, :picker, %__MODULE__{picker | error: State.format_error(reason)})}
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
end
