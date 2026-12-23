defmodule H.Accounts.Config do
  @moduledoc false

  @alias ~r/\A[a-z][a-z0-9_-]{0,31}\z/

  @limit 4096

  def read(dir) do
    case read_all(dir) do
      {:ok, %{sources: sources, active: active}} -> {:ok, sources, active}
      error -> error
    end
  end

  def read_all(dir) do
    path = Path.join(dir, "accounts.json")

    with {:ok, %File.Stat{type: :regular, size: size, links: 1}} when size <= @limit <-
           File.lstat(path),
         {:ok, body} when byte_size(body) <= @limit <- File.read(path),
         {:ok, %{"version" => 1, "openai_codex" => settings} = config} when map_size(config) == 2 <-
           JSON.decode(body),
         {:ok, parsed} <- parse_all(settings) do
      {:ok, parsed}
    else
      {:error, :enoent} -> {:ok, %{sources: [], active: nil, allow_credits: nil}}
      _ -> {:error, :invalid_accounts_json}
    end
  end

  def write(dir, sources, active, opts \\ []) do
    path = Path.join(dir, "accounts.json")

    with {:ok, existing} <- read_all(dir),
         {:ok, allow_credits} <-
           resolve_allow_credits(Keyword.get(opts, :allow_credits, existing.allow_credits)),
         codex =
           %{sources: sources, active: active}
           |> maybe_put_allow_credits(allow_credits),
         :ok <-
           H.Accounts.File.replace(
             dir,
             path,
             JSON.encode!(%{version: 1, openai_codex: codex}) <> "\n"
           ) do
      :ok
    else
      _ -> {:error, :account_config_unavailable}
    end
  end

  defp resolve_allow_credits(val) when is_nil(val) or is_boolean(val), do: {:ok, val}
  defp resolve_allow_credits(_), do: {:error, :invalid_allow_credits}

  defp maybe_put_allow_credits(map, val) when is_boolean(val),
    do: Map.put(map, :allow_credits, val)

  defp maybe_put_allow_credits(map, _), do: map

  def delete(dir) do
    path = Path.join(dir, "accounts.json")

    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _} -> {:error, :account_config_unavailable}
    end
  end

  def parse(settings) do
    case parse_all(settings) do
      {:ok, %{sources: sources, active: active}} when sources != [] ->
        {:ok, sources, active}

      _ ->
        {:error, :invalid_codex_sources}
    end
  end

  def parse_all(%{"sources" => sources} = settings)
      when is_list(sources) and length(sources) in 0..8 do
    active =
      cond do
        sources == [] -> Map.get(settings, "active")
        true -> Map.get(settings, "active", hd(sources))
      end

    allow_credits = Map.get(settings, "allow_credits")

    valid_keys? = Map.keys(settings) -- ["sources", "active", "allow_credits"] == []
    valid_sources? = Enum.all?(sources, &valid_source?/1) and Enum.uniq(sources) == sources
    valid_active? = if sources == [], do: is_nil(active), else: active in sources
    valid_credits? = is_nil(allow_credits) or is_boolean(allow_credits)
    non_empty_config? = sources != [] or is_boolean(allow_credits)

    if valid_keys? and valid_sources? and valid_active? and valid_credits? and non_empty_config? do
      {:ok, %{sources: sources, active: active, allow_credits: allow_credits}}
    else
      {:error, :invalid_codex_sources}
    end
  end

  def parse_all(_), do: {:error, :invalid_codex_sources}

  def valid_source?(source), do: is_binary(source) and Regex.match?(@alias, source)
end
