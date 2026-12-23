defmodule H.MCP.CLI do
  @moduledoc false
  alias H.MCP.{Config, HTTP}

  @help """
  hi-mcp / hi mcp — HTTPS MCP API client (no local process execution)

    hi-mcp [--cwd DIR] servers
    hi-mcp [--cwd DIR] inspect ID
    hi-mcp [--cwd DIR] add ID --url https://host/mcp [--token-env NAME] [--scope folder|global]
    hi-mcp [--cwd DIR] modify ID [--url https://host/mcp] [--token-env NAME] [--scope folder|global]
    hi-mcp [--cwd DIR] remove ID [--scope folder|global]
    hi-mcp [--cwd DIR] tools ID
    hi-mcp [--cwd DIR] call ID TOOL --args '{"key":"value"}'

  Exact folder .hi/mcp-servers.json overrides ~/.config/hi/mcp-servers.json by ID.
  Changes default to folder; --scope global writes host defaults. HTTPS only.
  """

  def main(args) do
    case run(args) do
      {:ok, :help} ->
        IO.write(@help)

      {:ok, value} ->
        IO.puts(Jason.encode!(value))

      {:error, reason} ->
        IO.puts(:stderr, "hi-mcp: #{reason}")
        System.halt(1)
    end
  end

  def run(args) when is_list(args) do
    with {:ok, cwd, args} <- cwd(args) do
      case args do
        [] ->
          {:ok, :help}

        [help] when help in ["help", "--help", "-h"] ->
          {:ok, :help}

        ["servers"] ->
          with {:ok, servers} <- Config.effective(cwd, home()) do
            {:ok,
             %{
               "servers" =>
                 Enum.map(Enum.sort(servers), fn {id, {_, scope}} ->
                   %{"id" => id, "scope" => scope}
                 end)
             }}
          end

        ["inspect", id] ->
          with {:ok, servers} <- Config.effective(cwd, home()),
               {:ok, {server, scope}} <- fetch(servers, id) do
            {:ok, Map.merge(%{"id" => id, "scope" => scope}, server)}
          end

        ["tools", id] ->
          with {:ok, servers} <- Config.effective(cwd, home()),
               {:ok, {server, _}} <- fetch(servers, id),
               {:ok, tools} <- HTTP.tools(server) do
            {:ok, %{"server" => id, "tools" => tools}}
          end

        ["call", id, tool, "--args", json] when byte_size(json) <= 1_048_576 ->
          with {:ok, args} <- decode_tool_args(json),
               {:ok, servers} <- Config.effective(cwd, home()),
               {:ok, {server, _}} <- fetch(servers, id),
               {:ok, result} <- HTTP.call(server, tool, args) do
            {:ok, %{"server" => id, "tool" => tool, "result" => result}}
          end

        [op, id | rest] when op in ["add", "modify", "remove"] ->
          with {:ok, scope, fields} <- parse_options(rest, op, %{}, "folder"),
               path <-
                 if(scope == "folder",
                   do: Config.folder_path(cwd),
                   else: Config.global_path(home())
                 ),
               {:ok, _} <- Config.change(path, operation(op), id, fields) do
            {:ok, %{"server" => id, "scope" => scope, "operation" => op}}
          end

        _ ->
          {:error, "invalid arguments; run hi-mcp --help"}
      end
    end
  end

  defp operation("add"), do: :add
  defp operation("modify"), do: :modify
  defp operation("remove"), do: :remove

  defp decode_tool_args(json) do
    case Jason.decode(json) do
      {:ok, args} when is_map(args) -> {:ok, args}
      {:ok, _} -> {:error, "tool arguments must be a JSON object"}
      {:error, %Jason.DecodeError{}} -> {:error, "invalid JSON tool arguments"}
    end
  end

  defp fetch(servers, id) do
    case Map.fetch(servers, id) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, "MCP server is not configured"}
    end
  end

  defp cwd(["--cwd", path | rest]) when is_binary(path) do
    if Path.type(path) == :absolute and File.dir?(path),
      do: {:ok, Path.expand(path), rest},
      else: {:error, "--cwd must be an absolute directory"}
  end

  defp cwd(args), do: {:ok, File.cwd!(), args}
  defp home, do: System.user_home!()

  defp parse_options([], "remove", fields, scope) do
    if fields == %{}, do: {:ok, scope, fields}, else: {:error, "remove accepts only --scope"}
  end

  defp parse_options([], "add", fields, scope) do
    if Map.has_key?(fields, "url"), do: {:ok, scope, fields}, else: {:error, "add requires --url"}
  end

  defp parse_options([], _op, fields, scope), do: {:ok, scope, fields}

  defp parse_options(["--scope", scope | rest], op, fields, _old)
       when scope in ["folder", "global"],
       do: parse_options(rest, op, fields, scope)

  defp parse_options(["--url", url | rest], op, fields, scope),
    do: parse_options(rest, op, Map.put(fields, "url", url), scope)

  defp parse_options(["--token-env", env | rest], op, fields, scope),
    do: parse_options(rest, op, Map.put(fields, "token_env", env), scope)

  defp parse_options(_, _, _, _), do: {:error, "invalid MCP options; run hi-mcp --help"}
end
