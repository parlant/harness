defmodule H.Daemon.WorkspaceAgents do
  @moduledoc false

  alias H.{Daemon.Review, EnvRegistry, ExecutionEnv}

  @filename "AGENTS.md"

  def read(env_id, cwd, opts) when is_binary(env_id) and is_binary(cwd) and is_list(opts) do
    with {:ok, workspace} <- resolve(env_id, cwd, opts),
         {:ok, %{kind: :text} = file} <- Review.read(workspace, @filename, :working) do
      {:ok, Map.take(file, [:text, :revision])}
    end
  end

  def read(_, _, _), do: {:error, :invalid_path}

  def save(env_id, cwd, revision, text, opts)
      when is_binary(env_id) and is_binary(cwd) and is_binary(revision) and is_binary(text) and
             is_list(opts) do
    with {:ok, workspace} <- resolve(env_id, cwd, opts) do
      Review.save(
        workspace,
        @filename,
        revision,
        text,
        {Keyword.get(opts, :workspace_lease, H.WorkspaceLease),
         {{env_id, cwd}, :workspace_agents, make_ref()}}
      )
    end
  end

  def save(_, _, _, _, _), do: {:error, :invalid_edit}

  defp resolve(env_id, cwd, opts) do
    with {:ok, workspace} <- EnvRegistry.resolve_workspace(env_id, cwd, opts),
         {:ok, env} <- ExecutionEnv.bind_canonical_cwd(workspace.env, workspace.cwd) do
      {:ok, %{workspace | env: env, cwd: ExecutionEnv.cwd(env)}}
    else
      {:error, :unknown_environment} -> {:error, :workspace_unavailable}
      {:error, reason} when reason in [:enoent, :enotdir] -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end
end
