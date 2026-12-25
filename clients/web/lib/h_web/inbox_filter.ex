defmodule HWeb.InboxFilter do
  @moduledoc "URL-backed filters shared by the Inbox and session navigation."

  use HWeb, :verified_routes

  alias HWeb.CatalogState

  @modes ~w(inbox attention running archived all)

  defstruct mode: "inbox", query: "", workspace: nil, tag: nil, subsessions: false

  @type t :: %__MODULE__{
          mode: String.t(),
          query: String.t(),
          workspace: nil | {String.t(), String.t()},
          tag: nil | String.t(),
          subsessions: boolean()
        }

  def from_params(params) do
    %__MODULE__{
      mode: if(params["filter"] in @modes, do: params["filter"], else: "inbox"),
      query: text(params["q"]) || "",
      workspace: workspace(params["env_id"] || "host", params["cwd"]),
      tag: text(params["tag"]),
      subsessions: params["subsessions"] in ["1", "true", true]
    }
  end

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

  defp decode_workspace_param(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, [env_id, cwd]} -> {env_id, cwd}
      _ -> {nil, nil}
    end
  end

  defp decode_workspace_param(_), do: {nil, nil}

  def params(filter) do
    %{}
    |> put_nondefault(:filter, filter.mode, "inbox")
    |> put_nondefault(:q, filter.query, "")
    |> put_nondefault(:tag, filter.tag, nil)
    |> put_nondefault(:subsessions, if(filter.subsessions, do: "1", else: nil), nil)
    |> maybe_put_workspace_params(filter.workspace)
  end

  defp maybe_put_workspace_params(params, nil), do: params

  defp maybe_put_workspace_params(params, {env_id, cwd}) do
    params |> Map.put(:cwd, cwd) |> put_nondefault(:env_id, env_id, "host")
  end

  def inbox_path(filter), do: ~p"/inbox?#{params(filter)}"

  def session_path(sid, filter, from_inbox? \\ true, cid \\ nil, file \\ nil) do
    params =
      filter |> params() |> then(&if(from_inbox?, do: Map.put(&1, :from, "inbox"), else: &1))

    params = if file, do: Map.put(params, :file, file), else: params

    if cid do
      ~p"/sessions/#{sid}/conversations/#{cid}?#{params}"
    else
      ~p"/sessions/#{sid}?#{params}"
    end
  end

  def review_path(sid, filter, from_inbox?, cid \\ nil, file \\ nil) do
    query = params(filter)
    query = if from_inbox?, do: Map.put(query, :from, "inbox"), else: query
    query = if cid, do: Map.put(query, :conversation, cid), else: query
    query = if file, do: Map.put(query, :path, file), else: query
    ~p"/sessions/#{sid}/review?#{query}"
  end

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

  def workspace_value(nil), do: ""
  def workspace_value({env_id, cwd}), do: JSON.encode!([env_id, cwd])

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
