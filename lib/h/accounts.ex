defmodule H.Accounts do
  @moduledoc """
  Daemon-owned named accounts and login operations. Inference workers can
  resolve a credential; owner clients get only an explicitly projected view.
  """

  use GenServer

  alias H.Accounts.{ApiKeys, Codex, Config, LoginFlow, PolicyProjection, Vault}
  alias H.Credentials.Redacted
  alias H.Provider.Compatible

  @login_ttl 900_000
  @refresh_timeout 14_000
  @max_waiters 64

  @doc "Loads persisted account sources and returns the `H.Accounts` supervision spec."
  @spec boot(keyword()) :: {:ok, keyword(), [Supervisor.child_spec()]} | {:error, term()}
  def boot(opts) do
    dir = Keyword.fetch!(opts, :data_dir)

    with {:ok, %{sources: sources, active: active, allow_credits: allow_credits}} <-
           Config.read_all(dir) do
      {:ok, Keyword.put(opts, :accounts, __MODULE__),
       [
         {__MODULE__,
          data_dir: dir,
          sources: sources,
          active: active,
          allow_credits: allow_credits,
          name: __MODULE__,
          compatible_providers: opts[:compatible_providers] || %{}}
       ]}
    end
  end

  @doc "Starts the `H.Accounts` GenServer."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @doc "Returns sanitized managed provider account state enriched with optional policy status."
  @spec discover(GenServer.server() | nil, map() | nil) :: {:ok, map()} | {:error, term()}
  def discover(server, policy \\ nil)
  def discover(nil, _policy), do: {:ok, %{providers: []}}

  def discover(server, policy) do
    case call(server, :discover) do
      {:ok, payload} when is_map(policy) ->
        {:ok, PolicyProjection.enrich_discover(payload, policy)}

      other ->
        other
    end
  end

  @doc "Returns whether managed credentials are configured without refreshing anything."
  @spec configured?(GenServer.server() | nil) :: boolean()
  def configured?(nil), do: false
  def configured?(server) when is_pid(server), do: call(server, :configured) != false

  def configured?(server) when is_atom(server) do
    # The daemon owns and writes this marker, never a client. A single ETS
    # lookup avoids blocking a session coordinator behind a vault file sync.
    case :ets.whereis(server) do
      :undefined -> true
      table -> :ets.lookup_element(table, :configured, 2, true)
    end
  rescue
    ArgumentError -> true
  end

  @doc false
  @spec key_providers(GenServer.server()) :: [String.t()] | {:error, term()}
  def key_providers(server) when is_atom(server) do
    :ets.lookup_element(server, :key_providers, 2, [])
  rescue
    ArgumentError -> []
  end

  def key_providers(server), do: call(server, :key_providers)

  @doc "Lists configured API-key provider profile aliases without exposing secret keys."
  @spec api_keys(GenServer.server() | nil) :: {:ok, %{providers: [map()]}} | {:error, term()}
  def api_keys(server), do: call(server, :api_keys)

  @doc "Returns the validated, credential-free startup catalog and whether changes are pending."
  @spec provider_catalog(GenServer.server() | nil) :: {:ok, map()} | {:error, term()}
  def provider_catalog(server) do
    with {:ok, dir, running_providers} <- call(server, :provider_catalog_meta),
         {:ok, document, saved} <- Compatible.read(dir) do
      {:ok,
       %{
         providers: document["providers"],
         revision: Compatible.revision(document),
         pending?: saved != running_providers
       }}
    end
  end

  @doc false
  @spec idle?(GenServer.server() | nil, timeout()) :: boolean()
  def idle?(nil, _timeout), do: true

  def idle?(server, timeout) do
    GenServer.call(server, :idle, timeout) == true
  catch
    :exit, {:noproc, _} -> true
    :exit, _ -> false
  end

  @doc false
  @spec drained?(GenServer.server() | nil, timeout()) :: boolean()
  def drained?(nil, _timeout), do: true

  def drained?(server, timeout) do
    GenServer.call(server, :drained, timeout) == true
  catch
    :exit, {:noproc, _} -> true
    :exit, _ -> false
  end

  @doc false
  @spec active_refresh_count(GenServer.server() | nil, timeout()) :: non_neg_integer()
  def active_refresh_count(nil, _timeout), do: 0

  def active_refresh_count(server, timeout) do
    case GenServer.call(server, :active_refresh_count, timeout) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  catch
    :exit, _ -> 0
  end

  @doc "Stages one named provider for the next daemon boot without rebinding existing URLs."
  @spec stage_provider(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def stage_provider(server, params) do
    with {:ok, edit} <- Compatible.parse_edit(params),
         do: call(server, {:stage_provider, edit})
  end

  @doc "Removes one named provider from the staged catalog for the next daemon boot."
  @spec remove_provider(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def remove_provider(server, params) do
    with {:ok, removal} <- Compatible.parse_remove(params),
         do: call(server, {:remove_provider, removal})
  end

  @doc "Stores or updates a static API key alias for a provider."
  @spec put_api_key(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def put_api_key(
        server,
        %{"provider" => provider, "source" => source, "api_key" => key} = params
      )
      when map_size(params) == 3 do
    if Config.valid_source?(provider) and Config.valid_source?(source) and Vault.api_key?(key) do
      call(server, {:put_api_key, provider, source, %Redacted{value: key}})
    else
      {:error, :invalid_api_key_profile}
    end
  end

  def put_api_key(_server, _params), do: {:error, :invalid_api_key_profile}

  @doc "Selects the active stored API key alias for `provider`."
  @spec use_api_key(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def use_api_key(server, %{"provider" => provider, "source" => source} = params)
      when map_size(params) == 2 do
    if Config.valid_source?(provider) and Config.valid_source?(source),
      do: call(server, {:use_api_key, provider, source}),
      else: {:error, :invalid_api_key_profile}
  end

  def use_api_key(_server, _params), do: {:error, :invalid_api_key_profile}

  @doc "Removes a stored API key alias for `provider` (reassigning active or dropping provider)."
  @spec remove_api_key(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def remove_api_key(server, %{"provider" => provider, "source" => source} = params)
      when map_size(params) == 2 do
    if Config.valid_source?(provider) and Config.valid_source?(source),
      do: call(server, {:remove_api_key, provider, source}),
      else: {:error, :invalid_api_key_profile}
  end

  def remove_api_key(_server, _params), do: {:error, :invalid_api_key_profile}

  @doc false
  @spec resolve_api_key(GenServer.server() | nil, atom() | String.t()) ::
          {:ok, %{api_key: String.t()}} | :not_configured | {:error, term()}
  def resolve_api_key(server, provider) when is_atom(provider),
    do: resolve_api_key(server, Atom.to_string(provider))

  def resolve_api_key(server, provider) when is_binary(provider),
    do: call(server, {:api_key, provider})

  @doc false
  @spec codex_status(GenServer.server() | nil, [String.t()] | nil) ::
          :signed_in | :sign_in_required | :alias_mismatch | {:error, term()}
  def codex_status(server, sources), do: call(server, {:codex_status, sources})

  @doc "Registers a new Codex account source alias in `accounts.json`."
  @spec add(GenServer.server() | nil, map()) :: {:ok, %{source: String.t()}} | {:error, term()}
  def add(server, %{"source" => source} = params) when map_size(params) == 1 do
    if Config.valid_source?(source),
      do: call(server, {:add, source}),
      else: {:error, :invalid_login_request}
  end

  def add(_server, _params), do: {:error, :invalid_login_request}

  @doc "Starts or idempotently resumes a Codex device-code login flow."
  @spec start(GenServer.server() | nil, map()) :: {:ok, map()} | {:error, term()}
  def start(server, %{"provider" => provider, "request_id" => id} = params)
      when provider in ["openai_codex", "openai-codex"] and is_binary(id) and
             byte_size(id) in 1..80 do
    source = params["source"]

    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, id) and
         (is_nil(source) or Config.valid_source?(source)) and
         Map.keys(params) -- ["provider", "request_id", "source"] == [] do
      call(server, {:start, id, source})
    else
      {:error, :invalid_login_request}
    end
  end

  def start(_server, _params), do: {:error, :invalid_login_request}

  @doc "Queries status of or cancels an active/recent login operation."
  @spec operation(GenServer.server() | nil, :status | :cancel, map()) ::
          {:ok, map()} | {:error, term()}
  def operation(server, action, %{"operation" => ref} = params)
      when action in [:status, :cancel] and map_size(params) == 1 and is_binary(ref) and
             byte_size(ref) == 43 do
    call(server, {action, ref})
  end

  def operation(_server, _action, _params), do: {:error, :invalid_login_request}

  @doc "Persists the stock account selection for future requests."
  @spec activate(GenServer.server() | nil, map()) ::
          {:ok, %{active: String.t()}} | {:error, term()}
  def activate(server, %{"source" => source} = params) when map_size(params) == 1 do
    if Config.valid_source?(source),
      do: call(server, {:activate, source}),
      else: {:error, :invalid_login_request}
  end

  def activate(_server, _params), do: {:error, :invalid_login_request}

  @doc "Removes a Codex account source alias and its credential file from the vault."
  @spec remove(GenServer.server() | nil, map()) ::
          {:ok, %{removed: String.t(), active: String.t() | nil}} | {:error, term()}
  def remove(server, %{"source" => source} = params) when map_size(params) == 1 do
    if Config.valid_source?(source),
      do: call(server, {:remove, source}),
      else: {:error, :invalid_login_request}
  end

  def remove(_server, _params), do: {:error, :invalid_login_request}

  @doc "Updates whether Codex workspace credits are allowed, persisting the preference and applying it to an active policy."
  @spec set_codex_credits(GenServer.server() | nil, map(), map() | nil) ::
          {:ok, %{allow_credits: boolean()}} | {:error, term()}
  def set_codex_credits(server, params, policy \\ nil)

  def set_codex_credits(server, %{"allow_credits" => allow_credits} = params, policy)
      when map_size(params) == 1 and is_boolean(allow_credits) do
    with {:ok, payload} <- call(server, {:set_codex_credits, allow_credits}) do
      _ = PolicyProjection.apply_allow_credits(policy, allow_credits)
      {:ok, payload}
    end
  end

  def set_codex_credits(_server, _params, _policy), do: {:error, :invalid_login_request}

  @doc "Returns the persisted Codex `allow_credits` override (`true`, `false`, or `nil` when unset)."
  @spec codex_allow_credits(GenServer.server() | nil) :: boolean() | nil
  def codex_allow_credits(server) do
    case call(server, :codex_allow_credits) do
      val when is_boolean(val) -> val
      _ -> nil
    end
  end

  @doc "Resolves one named Codex credential (or the active stock account); never falls through."
  @spec resolve_codex(GenServer.server() | nil, :active | String.t(), integer()) ::
          {:ok, %{access_token: String.t(), account_id: String.t()}} | {:error, term()}
  def resolve_codex(
        server,
        source \\ :active,
        deadline \\ System.monotonic_time(:millisecond) + 15_000
      ) do
    timeout = max(1, deadline - System.monotonic_time(:millisecond))
    call(server, {:credential, source, deadline}, timeout)
  end

  @doc false
  def run_worker(%Redacted{
        value: %{owner: owner, key: key, fence: fence, mfa: {mod, fun, args}}
      })
      when is_list(args) do
    Process.flag(:sensitive, true)

    result =
      try do
        apply(mod, fun, args)
      rescue
        _ -> {:error, :worker_crashed}
      catch
        _, _ -> {:error, :worker_crashed}
      end

    send(owner, {:done, key, fence, result})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    Process.flag(:sensitive, true)
    sources = Keyword.fetch!(opts, :sources)
    dir = Keyword.fetch!(opts, :data_dir)
    compatible_providers = Keyword.get(opts, :compatible_providers, %{})
    providers = Enum.sort(H.Credentials.api_key_providers() ++ Map.keys(compatible_providers))

    with {:ok, vault, credentials} <- Vault.open(dir, sources),
         {:ok, keys} <- Vault.read_api_keys(vault) do
      table = if name = opts[:name], do: :ets.new(name, [:named_table, :protected])

      if table do
        :ets.insert(table, [{:configured, sources != []}, {:key_providers, Map.keys(keys)}])
      end

      {task_sup, owned_task_sup?} = resolve_task_supervisor(opts[:task_sup])

      {:ok,
       %{
         dir: dir,
         table: table,
         task_sup: task_sup,
         owned_task_sup?: owned_task_sup?,
         sources: sources,
         active: Keyword.get(opts, :active, List.first(sources)),
         allow_credits: Keyword.get(opts, :allow_credits),
         vault: vault,
         credentials: credentials,
         keys: keys,
         key_providers: providers,
         compatible_providers: compatible_providers,
         http: Keyword.get(opts, :http, &Req.post/1),
         ttl: Keyword.get(opts, :login_ttl, @login_ttl),
         poll_cap: Keyword.get(opts, :test_poll_cap, 120_000),
         login: nil,
         receipts: %{},
         refreshes: %{}
       }}
    else
      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :redacted)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:reason, :redacted)
    |> Map.replace(:log, [])
  end

  @impl true
  def handle_call(:idle, _from, state),
    do: {:reply, is_nil(state.login) and map_size(state.refreshes) == 0, state}

  def handle_call(:drained, _from, state),
    do: {:reply, map_size(state.refreshes) == 0, state}

  def handle_call(:active_refresh_count, _from, state),
    do: {:reply, map_size(state.refreshes), state}

  def handle_call(:key_providers, _from, state), do: {:reply, Map.keys(state.keys), state}

  def handle_call({:codex_status, pool}, _from, state),
    do: {:reply, Codex.status(state, pool), state}

  def handle_call(:configured, _from, state), do: {:reply, state.sources != [], state}

  def handle_call(:provider_catalog_meta, _from, state),
    do: {:reply, {:ok, state.dir, state.compatible_providers}, state}

  def handle_call({:stage_provider, {id, _, _, _} = edit}, _from, state) do
    credential_state =
      if Map.has_key?(state.keys, id), do: :credential_present, else: :credential_absent

    {:reply, Compatible.stage(state.dir, edit, state.compatible_providers, credential_state),
     state}
  end

  def handle_call({:remove_provider, removal}, _from, state),
    do: {:reply, Compatible.remove(state.dir, removal), state}

  def handle_call(:api_keys, _from, state), do: {:reply, ApiKeys.list(state), state}

  def handle_call({:api_key, provider}, _from, state),
    do: {:reply, ApiKeys.resolve(state, provider), state}

  def handle_call({:put_api_key, provider, source, %Redacted{value: key}}, _from, state) do
    case ApiKeys.put(state, provider, source, key) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:use_api_key, provider, source}, _from, state) do
    case ApiKeys.use_source(state, provider, source) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove_api_key, provider, source}, _from, state) do
    case ApiKeys.remove(state, provider, source) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:add, source}, _from, state) do
    case Codex.add_source(source, state) do
      {:ok, next_state} -> {:reply, {:ok, %{source: source}}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:discover, _from, state),
    do: {:reply, PolicyProjection.discover(state), state}

  def handle_call(:codex_allow_credits, _from, state),
    do: {:reply, state.allow_credits, state}

  def handle_call({:set_codex_credits, allow_credits}, _from, state) do
    case Codex.set_allow_credits(allow_credits, state) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:activate, source}, _from, state) do
    case Codex.activate_source(source, state) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:remove, source}, _from, state) do
    case Codex.remove_source(source, state) do
      {:ok, payload, next_state} -> {:reply, {:ok, payload}, next_state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:start, id, source}, _from, state) do
    now = System.monotonic_time(:millisecond)

    case LoginFlow.prepare_start(state, id, source, now) do
      {:existing, view, next_state} ->
        {:reply, {:ok, view}, next_state}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}

      {:begin, resolved_source, next_state} ->
        begin_login(id, resolved_source, now, next_state)
    end
  end

  def handle_call({action, ref}, _from, state) when action in [:status, :cancel] do
    now = System.monotonic_time(:millisecond)

    case LoginFlow.lookup_operation(state, action, ref, now) do
      {:ok, view} ->
        {:reply, {:ok, view}, state}

      :cancel_active ->
        {view, next_state} = finish_login(state, "cancelled")
        {:reply, {:ok, view}, next_state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:credential, source, deadline}, from, state) do
    source = if source == :active, do: state.active, else: source
    credential = state.credentials[source]

    cond do
      deadline <= System.monotonic_time(:millisecond) ->
        {:reply, {:error, :accounts_unavailable}, state}

      job = state.refreshes[source] ->
        if length(job.waiters) < @max_waiters do
          job = %{job | waiters: [from | job.waiters]}
          {:noreply, put_in(state.refreshes[source], job)}
        else
          {:reply, {:error, :accounts_busy}, state}
        end

      Codex.usable?(credential) ->
        {:reply, {:ok, Codex.dispatch_credential(credential)}, state}

      match?(%{source: ^source}, state.login) or not match?(%{"refresh_token" => _}, credential) ->
        {:reply, {:error, :credential_unavailable}, state}

      true ->
        # Record that this rotating grant may have been consumed before
        # dispatch. Neither VM loss nor a lost exchange response can replay it.
        blocked = Codex.reauth(credential)

        # Even a failed commit can have performed the rename. Fence the grant
        # in memory too until a new login or a reload of the on-disk record.
        state = put_in(state.credentials[source], blocked)

        case Vault.write(state.vault, source, blocked) do
          :ok ->
            job =
              launch(
                state.task_sup,
                {:refresh, source},
                {Codex, :refresh,
                 [
                   state.http,
                   credential["refresh_token"]
                 ]}
              )

            timer =
              Process.send_after(self(), {:refresh_timeout, source, job.fence}, @refresh_timeout)

            job = Map.merge(job, %{waiters: [from], timer: timer})
            {:noreply, put_in(state.refreshes[source], job)}

          {:error, _} ->
            {:reply, {:error, :credential_store_unavailable}, state}
        end
    end
  end

  @impl true
  def handle_info(
        {:done, {:login, ref}, fence, result},
        %{login: %{ref: ref, job: %{fence: fence}} = login} = state
      ) do
    Process.demonitor(login.job.monitor, [:flush])
    state = put_in(state.login.job, nil)

    if System.monotonic_time(:millisecond) >= login.deadline do
      {:noreply, elem(finish_login(state, "expired"), 1)}
    else
      {:noreply, advance_login(state, result)}
    end
  end

  def handle_info({:done, {:refresh, source}, fence, result}, state) do
    case state.refreshes[source] do
      %{fence: ^fence} = job ->
        Process.demonitor(job.monitor, [:flush])
        {:noreply, finish_refresh(state, source, result)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:refresh_timeout, source, fence}, state) do
    case state.refreshes[source] do
      %{fence: ^fence} = job ->
        Process.demonitor(job.monitor, [:flush])
        Process.exit(job.pid, :kill)
        {:noreply, finish_refresh(state, source, {:error, :refresh_interrupted})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:expire, ref}, %{login: %{ref: ref}} = state),
    do: {:noreply, elem(finish_login(state, "expired"), 1)}

  def handle_info({:poll, ref}, %{login: %{ref: ref, job: nil, code: code}} = state) do
    if System.monotonic_time(:millisecond) >= state.login.deadline do
      {:noreply, elem(finish_login(state, "expired"), 1)}
    else
      job = launch(state.task_sup, {:login, ref}, {Codex, :poll, [state.http, code]})
      {:noreply, %{state | login: %{state.login | job: job, timer: nil}}}
    end
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{login: %{job: %{monitor: monitor}}} = state) do
    {:noreply, elem(finish_login(state, "failed", :login_worker_lost), 1)}
  end

  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    case Enum.find(state.refreshes, fn {_, job} -> job.monitor == monitor end) do
      {source, _} -> {:noreply, finish_refresh(state, source, {:error, :refresh_interrupted})}
      nil -> {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    if state.login do
      Process.cancel_timer(state.login.expiry)
      if state.login.timer, do: Process.cancel_timer(state.login.timer)
    end

    for refresh <- Map.values(state.refreshes) do
      if refresh[:timer], do: Process.cancel_timer(refresh.timer)
    end

    for job <- [state.login && state.login.job | Map.values(state.refreshes)], job != nil do
      Process.demonitor(job.monitor, [:flush])
      Process.exit(job.pid, :kill)
    end

    if state.owned_task_sup? and is_pid(state.task_sup) and Process.alive?(state.task_sup) do
      Process.unlink(state.task_sup)

      try do
        Supervisor.stop(state.task_sup, :shutdown, 1_000)
      catch
        :exit, _ -> Process.exit(state.task_sup, :kill)
      end
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp call(server, msg, timeout \\ 3_000)
  defp call(nil, _msg, _timeout), do: {:error, :login_unavailable}

  defp call(server, msg, timeout) do
    GenServer.call(server, msg, timeout)
  catch
    :exit, _ -> {:error, :accounts_unavailable}
  end

  defp begin_login(id, source, now, state) do
    case Codex.add_source(source, state) do
      {:ok, state} ->
        ref = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        expiry = Process.send_after(self(), {:expire, ref}, state.ttl)
        job = launch(state.task_sup, {:login, ref}, {Codex, :request_code, [state.http]})

        login =
          LoginFlow.new_login(%{
            request_id: id,
            source: source,
            ref: ref,
            deadline: now + state.ttl,
            expiry: expiry,
            job: job
          })

        {:reply, {:ok, LoginFlow.view(login, now)}, %{state | login: login}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp advance_login(%{login: login} = state, result) do
    case LoginFlow.step(login, result, state.poll_cap) do
      {:schedule_poll, next_login, delay} ->
        timer = Process.send_after(self(), {:poll, next_login.ref}, delay)
        %{state | login: %{next_login | timer: timer}}

      {:exchange, next_login, grant} ->
        job =
          launch(
            state.task_sup,
            {:login, next_login.ref},
            {Codex, :exchange, [state.http, grant]}
          )

        %{state | login: %{next_login | job: job}}

      {:install, source, record} ->
        case Codex.install_record(state, source, record) do
          {:ok, next_state} -> elem(finish_login(next_state, "complete"), 1)
          {:error, reason} -> elem(finish_login(state, "failed", reason), 1)
        end

      {:finish, status, reason} ->
        elem(finish_login(state, status, reason), 1)
    end
  end

  defp finish_login(%{login: login} = state, status, reason \\ nil) do
    Process.cancel_timer(login.expiry)
    if login.timer, do: Process.cancel_timer(login.timer)

    if login.job do
      Process.demonitor(login.job.monitor, [:flush])
      Process.exit(login.job.pid, :kill)
    end

    now = System.monotonic_time(:millisecond)
    {view, receipt} = LoginFlow.build_receipt(login, status, reason, now)
    {view, %{state | login: nil, receipts: Map.put(state.receipts, login.request_id, receipt)}}
  end

  defp finish_refresh(state, source, result) do
    {job, refreshes} = Map.pop(state.refreshes, source)
    Process.cancel_timer(job.timer)
    state = %{state | refreshes: refreshes}

    {reply, state} =
      case result do
        {:ok, record} ->
          case Codex.install_record(state, source, record) do
            {:ok, state} -> {{:ok, Codex.dispatch_credential(record)}, state}
            {:error, :identity_mismatch} -> {{:error, :credential_unavailable}, state}
            {:error, reason} -> {{:error, reason}, state}
          end

        {:error, _} ->
          {{:error, :credential_unavailable}, state}
      end

    Enum.each(job.waiters, &GenServer.reply(&1, reply))
    state
  end

  defp launch(task_sup, key, {_mod, _fun, args} = mfa) when is_list(args) do
    owner = self()
    fence = make_ref()
    spec = %Redacted{value: %{owner: owner, key: key, fence: fence, mfa: mfa}}

    {:ok, pid} = Task.Supervisor.start_child(task_sup, __MODULE__, :run_worker, [spec])

    monitor = Process.monitor(pid)
    %{pid: pid, monitor: monitor, fence: fence}
  end

  defp resolve_task_supervisor(task_sup) when is_pid(task_sup), do: {task_sup, false}

  defp resolve_task_supervisor(task_sup) when is_atom(task_sup) and not is_nil(task_sup) do
    if Process.whereis(task_sup) != nil do
      {task_sup, false}
    else
      {:ok, pid} = Task.Supervisor.start_link()
      {pid, true}
    end
  end

  defp resolve_task_supervisor(_other) do
    {:ok, pid} = Task.Supervisor.start_link()
    {pid, true}
  end
end
