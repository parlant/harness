defmodule H.HTTP.Review do
  @moduledoc false

  import Plug.Conn

  alias H.HTTP.Responses

  def read_workspace_agents(conn) do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    with env_id when is_binary(env_id) <- conn.query_params["env_id"],
         cwd when is_binary(cwd) <- conn.query_params["cwd"],
         {:ok, file} <- apply(daemon, :read_workspace_agents, [env_id, cwd, daemon_opts]) do
      Responses.send_json(conn, 200, file)
    else
      {:error, reason} -> send_error(conn, reason)
      _ -> send_error(conn, :invalid_path)
    end
  end

  def save_workspace_agents(conn) do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    with %{"env_id" => env_id, "cwd" => cwd, "revision" => revision, "text" => text}
         when is_binary(env_id) and is_binary(cwd) and is_binary(revision) and is_binary(text) <-
           conn.body_params,
         {:ok, next_revision} <-
           apply(daemon, :save_workspace_agents, [env_id, cwd, revision, text, daemon_opts]) do
      Responses.send_json(conn, 200, %{"revision" => next_revision})
    else
      {:error, reason} -> send_error(conn, reason)
      _ -> send_error(conn, :invalid_edit)
    end
  end

  def open_workspace_review(conn) do
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    case apply(daemon, :open_workspace_review, [conn.body_params, daemon_opts]) do
      {:ok, %{session: session, seq: seq}} ->
        Responses.send_json(conn, 200, %{"session" => session, "seq" => seq})

      {:error, reason} ->
        Responses.send_route_error(conn, reason)
    end
  end

  def browse(conn, sid) do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)

    with {:ok, review_params} <- parse_review_query(conn.query_params),
         {:ok, payload} <- apply(daemon, :review_workspace, [sid, review_params, daemon_opts]) do
      Responses.send_json(conn, 200, wire_browse(payload))
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  def read_file(conn, sid) do
    conn = fetch_query_params(conn)
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    path = conn.query_params["path"]
    source = Map.get(conn.query_params, "source", "working")

    with :ok <- ensure_review_file_query(path, source),
         {:ok, offset_opts} <- parse_review_offset(conn.query_params) do
      case apply(daemon, :read_review_file, [sid, path, source, offset_opts ++ daemon_opts]) do
        {:ok, file} -> Responses.send_json(conn, 200, wire_file(file))
        {:error, reason} -> send_error(conn, reason)
      end
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  def save_file(conn, sid) do
    {daemon, daemon_opts} = Responses.daemon_config(conn)
    body = if is_map(conn.body_params), do: conn.body_params, else: %{}

    with path when is_binary(path) <- Map.get(body, "path"),
         revision when is_binary(revision) <- Map.get(body, "revision"),
         text when is_binary(text) <- Map.get(body, "text") do
      case apply(daemon, :save_review_file, [sid, path, revision, text, daemon_opts]) do
        {:ok, new_rev} -> Responses.send_json(conn, 200, %{"revision" => new_rev})
        {:error, reason} -> send_error(conn, reason)
      end
    else
      _ -> send_error(conn, :invalid_edit)
    end
  end

  def send_error(conn, :not_found),
    do: Responses.send_json(conn, 404, %{"error" => "session not found", "code" => "not_found"})

  def send_error(conn, reason) when reason in [:enoent, :not_in_head, :not_in_commit],
    do:
      Responses.send_json(conn, 404, %{
        "error" => Atom.to_string(reason),
        "code" => Atom.to_string(reason)
      })

  def send_error(conn, reason)
      when reason in [:file_changed, :workspace_busy, :read_only],
      do:
        Responses.send_json(conn, 409, %{
          "error" => Atom.to_string(reason),
          "code" => Atom.to_string(reason)
        })

  def send_error(conn, :symlink_not_followed),
    do:
      Responses.send_json(conn, 403, %{
        "error" => "symlink_not_followed",
        "code" => "symlink_not_followed"
      })

  def send_error(conn, reason)
      when reason in [
             :invalid_path,
             :invalid_commit,
             :commit_unavailable,
             :tree_too_large,
             :file_too_large,
             :unsupported_binary,
             :partial_unsupported,
             :invalid_offset,
             :not_text,
             :invalid_edit
           ],
      do:
        Responses.send_json(conn, 422, %{
          "error" => Atom.to_string(reason),
          "code" => Atom.to_string(reason)
        })

  def send_error(conn, {:quarantined, _} = reason),
    do: Responses.send_session_error(conn, reason)

  def send_error(conn, reason)
      when reason in [:daemon_draining, :workspace_unavailable, :harness_unavailable],
      do: Responses.send_session_error(conn, reason)

  def send_error(conn, :git_unavailable),
    do:
      Responses.send_json(conn, 503, %{
        "error" => "git_unavailable",
        "code" => "git_unavailable"
      })

  def send_error(conn, _reason),
    do:
      Responses.send_json(conn, 503, %{
        "error" => "review_unavailable",
        "code" => "review_unavailable"
      })

  defp parse_review_query(params) when is_map(params) do
    cond do
      Map.has_key?(params, "history") ->
        case parse_review_page(params["history"]) do
          {:ok, page} -> {:ok, %{history: page}}
          :error -> {:error, :invalid_path}
        end

      Map.has_key?(params, "commit") and not Map.has_key?(params, "dir") and
          not Map.has_key?(params, "page") ->
        commit = params["commit"]

        if is_binary(commit) do
          {:ok, %{commit: commit}}
        else
          {:error, :invalid_commit}
        end

      true ->
        dir = Map.get(params, "dir", "")
        changes? = Map.get(params, "changes") in ["true", "1"]

        with :ok <- ensure_review_dir(dir),
             {:ok, page} <- parse_review_page(Map.get(params, "page", "0")) do
          base = %{dir: dir, page: page}

          case Map.fetch(params, "commit") do
            {:ok, commit} when is_binary(commit) -> {:ok, Map.put(base, :commit, commit)}
            {:ok, _} -> {:error, :invalid_commit}
            :error -> {:ok, Map.put(base, :changes?, changes?)}
          end
        else
          :error -> {:error, :invalid_path}
          {:error, _} = err -> err
        end
    end
  end

  defp ensure_review_file_query(path, source)
       when is_binary(path) and path != "" and is_binary(source) and source != "",
       do: :ok

  defp ensure_review_file_query(_path, _source), do: {:error, :invalid_path}

  defp ensure_review_dir(dir) when is_binary(dir), do: :ok
  defp ensure_review_dir(_dir), do: {:error, :invalid_path}

  defp parse_review_page(page) when is_integer(page) and page in 0..100_000, do: {:ok, page}

  defp parse_review_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {n, ""} when n in 0..100_000 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_review_page(_), do: :error

  defp parse_review_offset(params) do
    case Map.fetch(params, "offset") do
      :error ->
        {:ok, []}

      {:ok, offset} when is_binary(offset) ->
        case Integer.parse(offset) do
          {value, ""} when value >= 0 -> {:ok, [offset: value]}
          _ -> {:error, :invalid_offset}
        end

      _ ->
        {:error, :invalid_offset}
    end
  end

  defp wire_browse(payload) when is_map(payload) do
    Map.new(payload, fn
      {:git, :not_git} -> {"git", "not_git"}
      {:git, :git_unavailable} -> {"git", "git_unavailable"}
      {:git, :parent_unavailable} -> {"git", "parent_unavailable"}
      {k, v} -> {Atom.to_string(k), v}
    end)
  end

  defp wire_file(%{kind: :text_page} = file) do
    %{
      "kind" => "text_page",
      "text" => file.text,
      "offset" => file.offset,
      "next_offset" => file.next_offset,
      "archived" => file.archived
    }
  end

  defp wire_file(%{kind: :text, preview: preview} = file) do
    wired_preview =
      case preview do
        {mode, mime} -> %{"mode" => Atom.to_string(mode), "mime" => mime}
        nil -> nil
      end

    %{
      "kind" => "text",
      "text" => file.text,
      "revision" => file.revision,
      "preview" => wired_preview,
      "archived" => file.archived
    }
  end

  defp wire_file(%{kind: :media} = file) do
    %{
      "kind" => "media",
      "mode" => Atom.to_string(file.mode),
      "mime" => file.mime,
      "bytes" => Base.encode64(file.bytes),
      "revision" => file.revision,
      "archived" => file.archived
    }
  end
end
