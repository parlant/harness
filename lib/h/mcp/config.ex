defmodule H.MCP.Config do
  @moduledoc """
  Explicit HTTPS MCP endpoints for the `hi-mcp` command line bridge.
  Folder entries override same-named host defaults; neither listing nor editing
  this data contacts an endpoint or installs executable code.
  """

  @max_bytes 131_072
  @id ~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/
  @env ~r/\A[A-Z][A-Z0-9_]{0,63}\z/

  def folder_path(cwd), do: Path.join([cwd, ".hi", "mcp-servers.json"])
  def global_path(home), do: Path.join([home, ".config", "hi", "mcp-servers.json"])

  def effective(cwd, home) do
    with {:ok, global} <- load(global_path(home)), {:ok, folder} <- load(folder_path(cwd)) do
      {:ok,
       global
       |> Map.new(fn {id, server} -> {id, {server, "global"}} end)
       |> Map.merge(Map.new(folder, fn {id, server} -> {id, {server, "folder"}} end))}
    end
  end

  def load(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        case File.lstat(Path.dirname(path)) do
          {:error, :enoent} ->
            {:ok, %{}}

          {:ok, _} ->
            case private_dir(Path.dirname(path)) do
              :ok -> {:ok, %{}}
              {:error, _} = error -> error
            end

          _ ->
            {:error, "MCP config directory must be a real directory"}
        end

      {:ok, %File.Stat{type: :regular, size: size, mode: mode, links: 1}}
      when size <= @max_bytes ->
        if Bitwise.band(mode, 0o077) != 0 do
          {:error, "MCP config must be private (chmod 600): #{path}"}
        else
          with :ok <- private_dir(Path.dirname(path)),
               {:ok, bytes} <- File.read(path),
               true <- byte_size(bytes) <= @max_bytes,
               {:ok, %{"version" => 1, "servers" => servers}} <- Jason.decode(bytes),
               :ok <- validate_servers(servers) do
            {:ok, servers}
          else
            _ -> {:error, "invalid MCP configuration: #{path}"}
          end
        end

      _ ->
        {:error, "MCP config must be a regular file <= #{@max_bytes} bytes: #{path}"}
    end
  end

  def validate_servers(servers) when is_map(servers) and map_size(servers) <= 32 do
    if Enum.all?(servers, fn {id, server} -> valid_id?(id) and valid_server?(server) end),
      do: :ok,
      else: {:error, "invalid MCP server ID or endpoint"}
  end

  def validate_servers(_), do: {:error, "invalid MCP server catalog"}

  def valid_id?(id), do: is_binary(id) and Regex.match?(@id, id)

  def valid_server?(%{"url" => url} = server) when map_size(server) <= 2 do
    env = Map.get(server, "token_env")

    if is_binary(url) and byte_size(url) <= 2048 do
      case URI.new(url) do
        {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil} = uri}
        when is_binary(host) and host != "" and byte_size(host) <= 253 ->
          uri.port in [nil, 443] and uri.query == nil and
            not String.contains?(url, ["\r", "\n", "\0"]) and
            (is_nil(env) or
               (is_binary(env) and Regex.match?(@env, env) and
                  not String.starts_with?(env, ["H_", "OPENAI_", "ANTHROPIC_"]))) and
            Map.keys(server) -- ["url", "token_env"] == []

        _ ->
          false
      end
    else
      false
    end
  end

  def valid_server?(_), do: false

  @doc "Writes a scoped change atomically; the caller must explicitly choose the scope."
  def change(path, operation, id, fields \\ %{}) do
    with :ok <- ensure_valid_id(id),
         {:ok, servers} <- load(path),
         {:ok, updated} <- transition(servers, operation, id, fields),
         :ok <- validate_servers(updated),
         :ok <- ensure_private_dir(Path.dirname(path)) do
      bytes = Jason.encode!(%{"version" => 1, "servers" => updated})

      case H.Accounts.File.replace(Path.dirname(path), path, bytes) do
        :ok -> {:ok, updated}
        {:error, reason} -> {:error, "MCP config write failed: #{inspect(reason)}"}
      end
    end
  end

  defp ensure_valid_id(id) do
    if valid_id?(id), do: :ok, else: {:error, "invalid MCP server ID"}
  end

  defp transition(servers, :add, id, _fields) when is_map_key(servers, id),
    do: {:error, "server already exists in this scope"}

  defp transition(servers, :add, id, fields),
    do: {:ok, Map.put(servers, id, fields)}

  defp transition(servers, :modify, id, fields) when is_map_key(servers, id),
    do: {:ok, Map.update!(servers, id, &Map.merge(&1, fields))}

  defp transition(servers, :remove, id, _fields) when is_map_key(servers, id),
    do: {:ok, Map.delete(servers, id)}

  defp transition(_servers, op, _id, _fields) when op in [:modify, :remove],
    do: {:error, "server not found in this scope"}

  defp ensure_private_dir(dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        with :ok <- ensure_parent_dir(Path.dirname(dir)),
             :ok <- File.mkdir(dir),
             :ok <- File.chmod(dir, 0o700),
             do: :ok

      {:ok, %File.Stat{type: :directory}} ->
        private_dir(dir)

      _ ->
        {:error, "MCP config directory must be a real directory"}
    end
  end

  defp ensure_parent_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:error, :enoent} ->
        if dir == Path.dirname(dir) do
          {:error, "MCP config parent must be a real directory"}
        else
          with :ok <- ensure_parent_dir(Path.dirname(dir)),
               :ok <- File.mkdir(dir),
               :ok <- File.chmod(dir, 0o700),
               do: :ok
        end

      _ ->
        {:error, "MCP config parent must be a real directory"}
    end
  end

  defp private_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0,
          do: :ok,
          else: {:error, "MCP config directory must be private (chmod 700)"}

      _ ->
        {:error, "MCP config directory must be a real directory"}
    end
  end
end
