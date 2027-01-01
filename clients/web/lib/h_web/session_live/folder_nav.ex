defmodule HWeb.SessionLive.FolderNav do
  @moduledoc """
  Cohesive sidebar folder-navigation and Inbox neighbor caret state for `HWeb.SessionLive`.
  """

  alias HWeb.{CatalogState, InboxFilter}

  @type neighbors :: %{previous: map() | nil, next: map() | nil}

  @type t :: %__MODULE__{
          groups: [map()],
          filter: InboxFilter.t(),
          subsessions_count: non_neg_integer(),
          show_subsessions?: boolean(),
          inbox_neighbors: neighbors() | nil
        }

  defstruct groups: [],
            filter: %InboxFilter{},
            subsessions_count: 0,
            show_subsessions?: false,
            inbox_neighbors: nil

  @doc """
  Projects `%FolderNav{}` groups, counts, and Inbox prev/next neighbor carets
  from the live `catalog`, current `session`, `session_id`, `inbox_filter`, and
  `from_inbox?` flag.
  """
  @spec project(t(), map()) :: t()
  def project(%__MODULE__{} = folder_nav, ctx) when is_map(ctx) do
    %{
      catalog: catalog,
      session: session,
      session_id: sid,
      inbox_filter: filter,
      from_inbox?: from_inbox?
    } = ctx

    {workspace, folder_sessions} = scoped_sessions(catalog, session, sid)
    include_subsessions? = folder_nav.show_subsessions?

    folder_groups =
      CatalogState.group_by_workspace(folder_sessions, include_subsessions: include_subsessions?)

    neighbors =
      if from_inbox? and is_binary(sid) do
        opts = [include_subsessions: filter.subsessions]

        filter
        |> InboxFilter.scope(catalog.sessions)
        |> CatalogState.filter_sessions(filter.mode, "", opts)
        |> CatalogState.group_by_workspace(opts)
        |> Enum.flat_map(&inbox_order(&1.sessions))
        |> inbox_neighbors(sid)
      end

    %__MODULE__{
      folder_nav
      | groups: folder_groups,
        filter: %InboxFilter{workspace: workspace, subsessions: include_subsessions?},
        subsessions_count: CatalogState.subsession_count(folder_sessions),
        inbox_neighbors: neighbors
    }
  end

  @doc "Resolves normalized parent session lineage from `session` or `catalog`."
  @spec resolve_parent(map() | nil, map() | nil, String.t() | nil) :: map() | nil
  def resolve_parent(_session, _catalog, nil), do: nil

  def resolve_parent(session, catalog, session_id) do
    raw_parent =
      cond do
        is_map(session) and not is_nil(Map.get(session, :parent)) ->
          session.parent

        is_map(catalog) ->
          case Map.get(catalog.by_id, session_id) do
            %{parent: parent} when not is_nil(parent) -> parent
            _ -> nil
          end

        true ->
          nil
      end

    CatalogState.normalize_parent(raw_parent)
  end

  @doc """
  Resolves `{workspace, sessions}` for the root folder of `session_id` (walking up
  subsession lineage so viewing a subsession stays anchored to its root workspace).
  """
  @spec scoped_sessions(CatalogState.t(), map() | nil, String.t() | nil) ::
          {{String.t(), String.t()} | nil, [map()]}
  def scoped_sessions(_catalog, _session, nil), do: {nil, []}

  def scoped_sessions(catalog, session, sid) when is_map(catalog) and is_binary(sid) do
    current = catalog.by_id[sid] || session
    current_root = resolve_root_session(catalog, current)
    workspace = if current_root, do: {current_root.env_id, current_root.cwd}

    visible_roots =
      Enum.filter(catalog.sessions, fn s ->
        CatalogState.root_session?(s) and workspace == {s.env_id, s.cwd} and
          (s.session_id == sid or
             (not is_nil(current_root) and s.session_id == current_root.session_id) or
             not s.archived)
      end)

    visible_root_ids = MapSet.new(visible_roots, & &1.session_id)

    visible_subsessions =
      Enum.filter(catalog.sessions, fn s ->
        CatalogState.subsession?(s) and (s.session_id == sid or not s.archived) and
          case CatalogState.ancestor_root_id(s, catalog.by_id) do
            nil -> s.session_id == sid
            root_id -> MapSet.member?(visible_root_ids, root_id)
          end
      end)

    {workspace, visible_roots ++ visible_subsessions}
  end

  defp resolve_root_session(catalog, current) do
    if not is_nil(current) and CatalogState.subsession?(current) do
      case CatalogState.ancestor_root_id(current, catalog.by_id) do
        nil -> current
        root_id -> catalog.by_id[root_id] || current
      end
    else
      current
    end
  end

  defp inbox_order(sessions), do: Enum.flat_map(sessions, &[&1 | inbox_order(&1.children)])

  defp inbox_neighbors(sessions, sid) do
    case Enum.split_while(sessions, &(&1.session_id != sid)) do
      {before, [_current | after_current]} ->
        %{previous: List.last(before), next: List.first(after_current)}

      _ ->
        nil
    end
  end
end
