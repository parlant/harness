defmodule HWeb.CatalogActions do
  @moduledoc """
  Shared session and branch catalog mutation helpers for `InboxLive` and
  `WorkspaceLive`, keeping LiveView modules as thin event orchestrators.
  """

  alias HWeb.{Backend, BranchTriage, CatalogState, SessionRename}

  @type outcome :: {:ok, CatalogState.t()} | {:error, term()} | :noop

  @doc "Toggles `needs_attention` on a root session from event `params`."
  @spec toggle_attention(CatalogState.t(), map()) :: outcome()
  def toggle_attention(catalog, %{"sid" => sid, "needs-attention" => raw_val})
      when is_map(catalog) and is_binary(sid) do
    apply_result(catalog, Backend.triage_session(sid, %{"needs_attention" => raw_val == "true"}))
  end

  def toggle_attention(_catalog, _params), do: :noop

  @doc "Renames a live unarchived session via its root conversation command."
  @spec rename_session(CatalogState.t(), map()) :: outcome()
  def rename_session(catalog, %{"sid" => sid, "title" => title})
      when is_map(catalog) and is_binary(sid) and is_binary(title) do
    case catalog.by_id[sid] do
      %{status: "ok", archived: false, root_conversation_id: cid} ->
        apply_result(catalog, SessionRename.rename(sid, cid, title))

      _ ->
        :noop
    end
  end

  def rename_session(_catalog, _params), do: :noop

  @doc "Updates branch triage (`title` / `archived` / `needs_attention`) from event `params`."
  @spec triage_branch(CatalogState.t(), map()) :: outcome()
  def triage_branch(catalog, %{"sid" => sid, "cid" => cid} = params)
      when is_map(catalog) and is_binary(sid) and is_binary(cid) and cid != "" do
    attrs = BranchTriage.params(params)
    apply_result(catalog, Backend.triage_branch(sid, cid, attrs))
  end

  def triage_branch(_catalog, _params), do: :noop

  @doc "Stops active work on `sid` from event `params`."
  @spec stop_session(CatalogState.t(), map()) :: outcome()
  def stop_session(catalog, %{"sid" => sid}) when is_map(catalog) and is_binary(sid) do
    apply_result(catalog, Backend.stop_session(sid, %{}))
  end

  def stop_session(_catalog, _params), do: :noop

  @doc "Archives `sid` (optionally stopping active work when `\"stop\" => \"true\"`)."
  @spec archive_session(CatalogState.t(), map()) :: outcome()
  def archive_session(catalog, %{"sid" => sid} = params)
      when is_map(catalog) and is_binary(sid) do
    stop? = params["stop"] == "true"
    apply_result(catalog, Backend.archive_session(sid, %{"archived" => true, "stop" => stop?}))
  end

  def archive_session(_catalog, _params), do: :noop

  @doc "Unarchives `sid` from event `params`."
  @spec unarchive_session(CatalogState.t(), map()) :: outcome()
  def unarchive_session(catalog, %{"sid" => sid}) when is_map(catalog) and is_binary(sid) do
    apply_result(catalog, Backend.archive_session(sid, %{"archived" => false}))
  end

  def unarchive_session(_catalog, _params), do: :noop

  defp apply_result(catalog, {:ok, %{session: updated}}),
    do: {:ok, CatalogState.upsert_session(catalog, updated)}

  defp apply_result(_catalog, {:error, reason}), do: {:error, reason}
end
