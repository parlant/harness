defmodule H.Accounts.Codex do
  @moduledoc false

  alias H.Accounts.{Config, Vault}

  # Codex first-party device protocol. This is not a public third-party OAuth
  # contract. No endpoint settings, auth-store discovery, redirect or retry.
  @issuer "https://auth.openai.com"
  @client_id "app_EMoamEEZ73f0CkXaXp7hrann"
  @verification_url @issuer <> "/codex/device"
  @refresh_margin 30_000

  def verification_url, do: @verification_url

  def user_code?(code), do: is_binary(code) and Regex.match?(~r/\A[A-Z0-9-]{4,24}\z/, code)

  def usable?(%{"expires_at_ms" => expiry}),
    do: expiry > System.system_time(:millisecond) + @refresh_margin

  def usable?(_), do: false

  def reauth(record),
    do: record |> Map.take(["account_id", "subject"]) |> Map.put("state", "reauth")

  def dispatch_credential(record),
    do: %{access_token: record["access_token"], account_id: record["account_id"]}

  def status(state, pool) do
    sources = if pool, do: Enum.filter(pool, &(&1 in state.sources)), else: [state.active]

    cond do
      sources == [] and state.sources != [] -> :alias_mismatch
      Enum.any?(sources, &match?(%{"refresh_token" => _}, state.credentials[&1])) -> :signed_in
      true -> :sign_in_required
    end
  end

  def install_record(state, source, record) do
    existing = state.credentials[source]

    cond do
      existing && reauth(existing) != reauth(record) ->
        {:error, :identity_mismatch}

      Enum.any?(state.credentials, fn {id, other} ->
        id != source and reauth(other) == reauth(record)
      end) ->
        {:error, :identity_already_configured}

      Vault.write(state.vault, source, record) == :ok ->
        {:ok, put_in(state.credentials[source], record)}

      true ->
        {:error, :credential_store_unavailable}
    end
  end

  def add_source(source, state) do
    cond do
      source in state.sources ->
        {:ok, state}

      length(state.sources) >= 8 ->
        {:error, :too_many_account_sources}

      true ->
        sources = state.sources ++ [source]
        active = state.active || source

        with {:ok, vault, records} <- Vault.open(state.dir, [source]),
             :ok <- Config.write(state.dir, sources, active, allow_credits: state.allow_credits) do
          if state.table, do: :ets.insert(state.table, {:configured, true})

          {:ok,
           %{
             state
             | sources: sources,
               active: active,
               vault: vault,
               credentials: Map.merge(state.credentials, records)
           }}
        end
    end
  end

  def activate_source(source, state) do
    cond do
      source not in state.sources ->
        {:error, :unknown_account_source}

      not match?(%{"refresh_token" => _}, state.credentials[source]) ->
        {:error, :credential_unavailable}

      true ->
        case Config.write(state.dir, state.sources, source, allow_credits: state.allow_credits) do
          :ok -> {:ok, %{active: source}, %{state | active: source}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  def remove_source(source, state) do
    cond do
      source not in state.sources ->
        {:error, :unknown_account_source}

      match?(%{source: ^source}, state.login) or Map.has_key?(state.refreshes, source) ->
        {:error, :login_busy}

      true ->
        remaining_sources = List.delete(state.sources, source)

        next_active =
          cond do
            remaining_sources == [] -> nil
            state.active == source -> hd(remaining_sources)
            true -> state.active
          end

        with :ok <- Vault.delete(state.vault, source),
             :ok <-
               write_or_delete_config(
                 state.dir,
                 remaining_sources,
                 next_active,
                 state.allow_credits
               ) do
          if state.table, do: :ets.insert(state.table, {:configured, remaining_sources != []})

          next_state = %{
            state
            | sources: remaining_sources,
              active: next_active,
              credentials: Map.delete(state.credentials, source)
          }

          {:ok, %{removed: source, active: next_active}, next_state}
        end
    end
  end

  def set_allow_credits(allow_credits, state) do
    case Config.write(state.dir, state.sources, state.active, allow_credits: allow_credits) do
      :ok -> {:ok, %{allow_credits: allow_credits}, %{state | allow_credits: allow_credits}}
      {:error, reason} -> {:error, reason}
    end
  end

  def request_code(http) do
    case post(http, "/api/accounts/deviceauth/usercode", json: %{client_id: @client_id}) do
      {:ok, status, %{"device_auth_id" => id, "interval" => interval} = body}
      when status in 200..299 ->
        code = body["user_code"] || body["usercode"]

        case parse_interval(interval) do
          {:ok, seconds} ->
            if Vault.token?(id) and byte_size(id) <= 512 and user_code?(code) do
              {:ok, %{device_id: id, user_code: code, interval_ms: seconds * 1000}}
            else
              {:error, :invalid_device_response}
            end

          :error ->
            {:error, :invalid_device_response}
        end

      {:ok, status, _} when status in [403, 404] ->
        {:error, :device_auth_unavailable}

      _ ->
        {:error, :device_request_failed}
    end
  end

  def poll(http, %{device_id: id, user_code: code}) do
    case post(http, "/api/accounts/deviceauth/token",
           json: %{device_auth_id: id, user_code: code}
         ) do
      {:ok, status, %{"authorization_code" => auth_code, "code_verifier" => verifier}}
      when status in 200..299 ->
        if Vault.token?(auth_code) and Vault.token?(verifier),
          do: {:ok, {auth_code, verifier}},
          else: {:error, :invalid_device_response}

      {:ok, _, %{"error" => "slow_down"}} ->
        :slow_down

      {:ok, _, %{"error" => "access_denied"}} ->
        {:error, :access_denied}

      {:ok, _, %{"error" => "expired_token"}} ->
        {:error, :expired}

      {:ok, status, _} when status in [403, 404] ->
        :pending

      _ ->
        {:error, :device_poll_failed}
    end
  end

  def exchange(http, {code, verifier}) do
    tokens(http,
      grant_type: "authorization_code",
      code: code,
      code_verifier: verifier,
      redirect_uri: @issuer <> "/deviceauth/callback"
    )
  end

  def refresh(http, token), do: tokens(http, grant_type: "refresh_token", refresh_token: token)

  defp tokens(http, form) do
    with {:ok, status, %{"access_token" => access, "refresh_token" => refresh} = body}
         when status in 200..299 <-
           post(http, "/oauth/token", form: [client_id: @client_id] ++ form),
         true <- Vault.token?(access) and Vault.token?(refresh),
         {:ok, claims} <- claims(access),
         %{"chatgpt_account_id" => account} <- claims["https://api.openai.com/auth"],
         subject when is_binary(subject) <- claims["sub"],
         expiry when is_integer(expiry) <- expiry(body, claims),
         record = %{
           "access_token" => access,
           "refresh_token" => refresh,
           "account_id" => account,
           "subject" => subject,
           "expires_at_ms" => expiry
         },
         true <- Vault.valid_record?(record) do
      {:ok, record}
    else
      _ -> {:error, :token_exchange_failed}
    end
  end

  # Claims on the access token returned directly by the fixed TLS endpoint
  # are routing/replacement metadata, not local authentication or ID tokens.
  defp claims(access) do
    with [_, payload, _] <- String.split(access, ".", parts: 4),
         {:ok, data} <- Base.url_decode64(payload, padding: false),
         {:ok, %{} = claims} <- JSON.decode(data) do
      {:ok, claims}
    else
      _ -> :error
    end
  end

  defp expiry(body, claims) do
    now = System.system_time(:millisecond)

    candidates =
      for {field, factor, base} <- [{body["expires_in"], 1000, now}, {claims["exp"], 1000, 0}],
          is_integer(field) and field > 0,
          do: field * factor + base

    case Enum.min(candidates, fn -> 0 end) do
      expiry when expiry > now and expiry <= now + 90 * 86_400_000 -> expiry
      _ -> nil
    end
  end

  defp post(http, path, params) do
    opts = [
      url: @issuer <> path,
      retry: false,
      redirect: false,
      connect_options: [timeout: 5_000],
      pool_timeout: 3_000,
      receive_timeout: 5_000
    ]

    case http.(opts ++ params) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      _ -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  defp parse_interval(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> parse_interval(n)
      _ -> :error
    end
  end

  defp parse_interval(n) when is_integer(n) and n in 1..120, do: {:ok, max(n, 5)}
  defp parse_interval(_), do: :error

  defp write_or_delete_config(dir, [], nil, nil), do: Config.delete(dir)

  defp write_or_delete_config(dir, sources, active, allow_credits),
    do: Config.write(dir, sources, active, allow_credits: allow_credits)
end
