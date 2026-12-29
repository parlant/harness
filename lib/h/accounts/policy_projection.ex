defmodule H.Accounts.PolicyProjection do
  @moduledoc false

  alias H.Accounts.Codex

  def discover(state) do
    sources =
      Enum.map(state.sources, fn source ->
        status =
          cond do
            Map.has_key?(state.refreshes, source) -> "refreshing"
            Codex.usable?(state.credentials[source]) -> "available"
            match?(%{"refresh_token" => _}, state.credentials[source]) -> "refresh_needed"
            state.credentials[source] -> "reauth_required"
            true -> "not_signed_in"
          end

        %{id: source, state: status, active: source == state.active}
      end)

    codex =
      %{id: "openai_codex", interaction: "device_code_v1", sources: sources}
      |> maybe_put_allow_credits(state.allow_credits)

    {:ok, %{providers: [codex]}}
  end

  def enrich_discover(%{providers: providers} = payload, policy) when is_map(policy) do
    status = fetch_policy_status(policy)

    updated =
      Enum.map(providers, fn
        %{id: "openai_codex"} = provider when is_map(status) ->
          apply_provider_status(provider, status)

        provider ->
          provider
      end)

    %{payload | providers: updated}
  end

  def enrich_discover(payload, _policy), do: payload

  def apply_allow_credits(%{module: mod}, allow_credits)
      when is_atom(mod) and is_boolean(allow_credits) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :set_allow_credits, 1) do
      try do
        mod.set_allow_credits(allow_credits)
      rescue
        _ -> :ok
      catch
        _, _ -> :ok
      end
    else
      :ok
    end
  end

  def apply_allow_credits(_, _), do: :ok

  defp fetch_policy_status(%{module: mod, sources: policy_sources})
       when is_atom(mod) and is_list(policy_sources) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :status, 1) do
      case safe_policy_status(mod, policy_sources) do
        %{} = status ->
          %{
            status_note: sanitize_status_note(Map.get(status, :status_note), 240),
            sources: sanitize_source_notes(Map.get(status, :sources)),
            allow_credits:
              if(is_boolean(Map.get(status, :allow_credits)),
                do: Map.get(status, :allow_credits),
                else: nil
              )
          }

        _ ->
          nil
      end
    else
      nil
    end
  end

  defp fetch_policy_status(_), do: nil

  defp apply_provider_status(provider, status) do
    source_notes = status.sources

    sources =
      Enum.map(provider.sources, fn source ->
        case Map.get(source_notes, source.id) do
          note when is_binary(note) -> Map.put(source, :status_note, note)
          _ -> source
        end
      end)

    provider = %{provider | sources: sources}

    provider =
      case status.status_note do
        note when is_binary(note) -> Map.put(provider, :status_note, note)
        _ -> provider
      end

    case status.allow_credits do
      val when is_boolean(val) -> Map.put(provider, :allow_credits, val)
      _ -> provider
    end
  end

  defp safe_policy_status(mod, policy_sources) do
    mod.status(policy_sources)
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp sanitize_source_notes(notes) when is_map(notes) do
    Enum.reduce(notes, %{}, fn
      {id, note}, acc when is_binary(id) ->
        case sanitize_status_note(note, 120) do
          nil -> acc
          clean -> Map.put(acc, id, clean)
        end

      _, acc ->
        acc
    end)
  end

  defp sanitize_source_notes(_), do: %{}

  defp sanitize_status_note(val, max_len) when is_binary(val) do
    val
    |> H.Credentials.sanitize()
    |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      str -> String.slice(str, 0, max_len)
    end
  end

  defp sanitize_status_note(_, _), do: nil

  defp maybe_put_allow_credits(provider, allow_credits) when is_boolean(allow_credits),
    do: Map.put(provider, :allow_credits, allow_credits)

  defp maybe_put_allow_credits(provider, _), do: provider
end
