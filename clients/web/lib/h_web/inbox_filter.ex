defmodule HWeb.InboxFilter do
  @moduledoc "URL-backed filters shared by the Inbox and session navigation."

  use HWeb, :verified_routes

  alias HWeb.CatalogState

  @modes ~w(inbox attention running archived all)

  @type t :: %__MODULE__{
          mode: String.t(),
          query: String.t(),
          workspace: nil | {String.t(), String.t()},
          tag: nil | String.t(),
          subsessions: boolean()
        }

  defstruct mode: "inbox", query: "", workspace: nil, tag: nil, subsessions: false

  @doc "Parses URL query parameters into an `%HWeb.InboxFilter{}`."
  @spec from_params(map()) :: t()
  def from_params(params) do
    %__MODULE__{
      mode: if(params["filter"] in @modes, do: params["filter"], else: "inbox"),
      query: text(params["q"]) || "",
      workspace: workspace(params["env_id"] || "host", params["cwd"]),
      tag: text(params["tag"]),
      subsessions: params["subsessions"] in ["1", "true", true]
    }
  end

  @doc "Updates `filter` from Inbox search/scope form parameters."
  @spec from_form(t(), map()) :: t()
  def from_form(filter, params) do
    {env_id, cwd} = decode_workspace_param(params["workspace"])

    from_params(%{
      "filter" => Map.get(params, "filter", filter.mode),
      "q" => params["q"],
      "env_id" => env_id,
      "cwd" => cwd,
      "tag" => params["tag"],
      "subsessions" => if(filter.subsessions, do: "1", else: nil)
    })
  end

  @doc "Encodes non-default filter fields into a URL query parameter map."
  @spec params(t()) :: map()
  def params(filter) do
    %{}
    |> put_nondefault(:filter, filter.mode, "inbox")
    |> put_nondefault(:q, filter.query, "")
    |> put_nondefault(:tag, filter.tag, nil)
    |> put_nondefault(:subsessions, if(filter.subsessions, do: "1", else: nil), nil)
    |> maybe_put_workspace_params(filter.workspace)
  end

  @doc "Returns `true` when `filter` restricts query, workspace, or tag scope."
  @spec scoped?(t()) :: boolean()
  def scoped?(%__MODULE__{query: query, workspace: workspace, tag: tag}) do
    query != "" or not is_nil(workspace) or not is_nil(tag)
  end

  @doc "Builds the `/inbox` path preserving `filter` query parameters."
  @spec inbox_path(t()) :: String.t()
  def inbox_path(filter), do: ~p"/inbox?#{params(filter)}"

  @doc "Builds a `/sessions/:sid` or `/sessions/:sid/conversations/:cid` path preserving `filter`."
  @spec session_path(String.t(), t(), boolean(), String.t() | nil, String.t() | nil) :: String.t()
  def session_path(sid, filter, from_inbox? \\ true, cid \\ nil, file \\ nil)

  def session_path(sid, filter, from_inbox?, cid, file) do
    params = params(filter)
    params = if from_inbox?, do: Map.put(params, :from, "inbox"), else: params
    params = if file, do: Map.put(params, :file, file), else: params

    if cid do
      ~p"/sessions/#{sid}/conversations/#{cid}?#{params}"
    else
      ~p"/sessions/#{sid}?#{params}"
    end
  end

  @doc "Builds a `/sessions/:sid/review` path preserving `filter` and optional conversation/file."
  @spec review_path(String.t(), t(), boolean(), String.t() | nil, String.t() | nil) :: String.t()
  def review_path(sid, filter, from_inbox?, cid \\ nil, file \\ nil) do
    query = params(filter)
    query = if from_inbox?, do: Map.put(query, :from, "inbox"), else: query
    query = if cid, do: Map.put(query, :conversation, cid), else: query
    query = if file, do: Map.put(query, :path, file), else: query
    ~p"/sessions/#{sid}/review?#{query}"
  end

  @doc "Returns whether a branch belongs in the current navigation filter."
  @spec show_branch?(t(), map()) :: boolean()
  def show_branch?(%__MODULE__{mode: "archived"}, branch), do: branch.archived
  def show_branch?(%__MODULE__{}, branch), do: not branch.archived

  @doc "Filters `sessions` by workspace, tag, and search query."
  @spec scope(t(), [CatalogState.session()]) :: [CatalogState.session()]
  def scope(filter, sessions) do
    by_id = Map.new(sessions, &{&1.session_id, &1})

    sessions
    |> Enum.filter(fn s ->
      target =
        if CatalogState.subsession?(s) and not is_nil(filter.workspace) do
          ancestor_root(s, by_id) || s
        else
          s
        end

      (is_nil(filter.workspace) or filter.workspace == {target.env_id, target.cwd}) and
        (is_nil(filter.tag) or filter.tag in target.tags or filter.tag in s.tags)
    end)
    |> CatalogState.filter_sessions("all", filter.query, include_subsessions: true)
  end

  @doc "Builds workspace and tag `<select>` option lists for Inbox scope controls."
  @spec options(t(), [CatalogState.session()]) :: map()
  def options(filter, sessions) do
    root_sessions = Enum.filter(sessions, &CatalogState.root_session?/1)

    workspaces =
      for s <- root_sessions, not s.archived, do: {s.env_id, s.cwd}

    selected_workspace =
      if filter.workspace && filter.workspace not in workspaces,
        do: workspace_option(filter.workspace)

    workspaces = workspaces |> Enum.uniq() |> Enum.map(&workspace_option/1) |> Enum.sort()

    tags =
      [filter.tag | Enum.flat_map(root_sessions, & &1.tags)]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    %{workspaces: workspaces, selected_workspace: selected_workspace, tags: tags}
  end

  @doc "Encodes `{env_id, cwd}` as a JSON form `<option>` value (or `\"\"` when `nil`)."
  @spec workspace_value({String.t(), String.t()} | nil) :: String.t()
  def workspace_value(nil), do: ""
  def workspace_value({env_id, cwd}), do: JSON.encode!([env_id, cwd])

  defp decode_workspace_param(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, [env_id, cwd]} -> {env_id, cwd}
      _ -> {nil, nil}
    end
  end

  defp decode_workspace_param(_), do: {nil, nil}

  defp maybe_put_workspace_params(params, nil), do: params

  defp maybe_put_workspace_params(params, {env_id, cwd}) do
    params |> Map.put(:cwd, cwd) |> put_nondefault(:env_id, env_id, "host")
  end

  defp workspace_option({env_id, cwd} = workspace) do
    {CatalogState.format_workspace_label(env_id, cwd, System.user_home()),
     workspace_value(workspace)}
  end

  defp ancestor_root(session, by_id, seen \\ MapSet.new())
  defp ancestor_root(%{parent: nil} = s, _by_id, _seen), do: s

  defp ancestor_root(%{session_id: sid, parent: %{session_id: psid}}, by_id, seen) do
    if MapSet.member?(seen, sid) do
      nil
    else
      case Map.get(by_id, psid) do
        nil -> nil
        parent -> ancestor_root(parent, by_id, MapSet.put(seen, sid))
      end
    end
  end

  defp ancestor_root(_, _by_id, _seen), do: nil

  defp workspace(env_id, "/" <> _ = cwd) do
    if text(env_id) && text(cwd), do: {env_id, cwd}
  end

  defp workspace(_, _), do: nil

  defp text(value) when is_binary(value) and value != "" do
    if String.valid?(value) and not String.contains?(value, <<0>>), do: value
  end

  defp text(_), do: nil

  defp put_nondefault(params, _, value, value), do: params
  defp put_nondefault(params, key, value, _), do: Map.put(params, key, value)
end
