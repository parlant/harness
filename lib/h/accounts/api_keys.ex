defmodule H.Accounts.ApiKeys do
  @moduledoc false

  alias H.Accounts.Vault

  def list(state) do
    providers =
      for provider <- state.key_providers do
        %{keys: keys, active: active} = Map.get(state.keys, provider, %{keys: %{}, active: nil})
        %{provider: provider, active: active, sources: Enum.sort(Map.keys(keys))}
      end

    {:ok, %{providers: providers}}
  end

  def resolve(state, provider) do
    case active_key_profile(state, provider) do
      {:ok, %{active: source, keys: keys}} -> {:ok, %{api_key: Map.fetch!(keys, source)}}
      _ -> :not_configured
    end
  end

  def put(state, provider, source, key) do
    profile = Map.get(state.keys, provider, %{active: source, keys: %{}})

    cond do
      provider not in state.key_providers ->
        {:error, :invalid_api_key_profile}

      map_size(profile.keys) < 8 or Map.has_key?(profile.keys, source) ->
        persist_keys(state, provider, put_in(profile.keys[source], key))

      true ->
        {:error, :too_many_account_sources}
    end
  end

  def use_source(state, provider, source) do
    case active_key_profile(state, provider) do
      {:error, :invalid_provider} ->
        {:error, :invalid_api_key_profile}

      {:ok, %{keys: keys} = profile} when is_map_key(keys, source) ->
        persist_keys(state, provider, %{profile | active: source})

      _ ->
        {:error, :unknown_account_source}
    end
  end

  def remove(state, provider, source) do
    case active_key_profile(state, provider) do
      {:ok, %{keys: keys, active: active} = profile} when is_map_key(keys, source) ->
        remaining = Map.delete(keys, source)

        {next_all, next_active} =
          if map_size(remaining) == 0 do
            {Map.delete(state.keys, provider), nil}
          else
            reassigned =
              if active == source,
                do: remaining |> Map.keys() |> Enum.sort() |> hd(),
                else: active

            {Map.put(state.keys, provider, %{profile | keys: remaining, active: reassigned}),
             reassigned}
          end

        case Vault.write_api_keys(state.vault, next_all) do
          :ok ->
            if state.table, do: :ets.insert(state.table, {:key_providers, Map.keys(next_all)})

            {:ok, %{removed: source, provider: provider, active: next_active},
             %{state | keys: next_all}}

          {:error, reason} ->
            {:error, reason}
        end

      _ ->
        {:error, :unknown_account_source}
    end
  end

  defp persist_keys(state, provider, profile) do
    all = Map.put(state.keys, provider, profile)

    case Vault.write_api_keys(state.vault, all) do
      :ok ->
        if state.table, do: :ets.insert(state.table, {:key_providers, Map.keys(all)})
        {:ok, %{provider: provider, active: profile.active}, %{state | keys: all}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp active_key_profile(state, provider) do
    if provider in state.key_providers do
      case Map.fetch(state.keys, provider) do
        {:ok, profile} -> {:ok, profile}
        :error -> {:error, :not_configured}
      end
    else
      {:error, :invalid_provider}
    end
  end
end
