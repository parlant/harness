defmodule H.Provider.ModelDiscovery do
  @moduledoc false
  use GenServer
  require Logger

  alias H.Provider.ModelListings

  @cache_file "provider-model-cache.json"
  @config_file "models.json"
  @refresh_ms :timer.minutes(30)
  @config_check_ms :timer.minutes(1)
  @max_file_bytes 4_000_000
  @max_rows 2_000
  @providers ~w(openai openai_codex anthropic google google_vertex deepseek openrouter ollama)a
  @model_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:@\/-]{0,159}\z/
  @fields [
    {:name, :non_empty_string},
    {:context, {:int, min: 1, max: 10_000_000}},
    {:output, {:int, min: 1, max: 10_000_000}},
    {:reasoning, :boolean},
    {:images, :boolean},
    {:tools, :boolean},
    {:responses_lite, :boolean},
    {:thinking_types, {:list, {:enum, ~w(adaptive enabled disabled between_tools)}}},
    {:input_price, :any},
    {:output_price, :any},
    {:cache_read_price, :any},
    {:cache_write_price, :any}
  ]
  @config_default %{models: %{}, disabled: [], refresh?: true}
  @prices ~w(input_price output_price cache_read_price cache_write_price)a

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def snapshot(nil), do: {%{}, %{}}

  def snapshot(table) when is_atom(table) do
    case :ets.lookup(table, :snapshot) do
      [{:snapshot, cached, overrides}] -> {cached, overrides}
      _ -> {%{}, %{}}
    end
  rescue
    ArgumentError -> {%{}, %{}}
  end

  def check_config(dir) do
    case read_config(dir) do
      {:ok, _settings} -> :ok
      error -> error
    end
  end

  @doc false
  def fetch_providers(providers, fetch, config) do
    for provider <- providers, into: %{} do
      result =
        try do
          with {:ok, rows} <- fetch.(provider, config), do: normalize_rows(rows, provider)
        rescue
          _ -> :error
        catch
          _, _ -> :error
        end

      {provider, result}
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :data_dir)
    name = Keyword.get(opts, :name, __MODULE__)
    table = :ets.new(name, [:set, :named_table, :protected, read_concurrency: true])

    {task_sup, owned_task_sup?} = resolve_task_supervisor(opts[:task_sup])

    state = %{
      dir: dir,
      table: table,
      task_sup: task_sup,
      owned_task_sup?: owned_task_sup?,
      config: @config_default,
      invalid_config?: false,
      cached: read_cache(dir),
      cache_dirty?: false,
      worker: nil,
      refresh_timer: nil,
      refresh_token: nil,
      check_timer: nil,
      provider_config: Keyword.get(opts, :provider_config, %{}),
      auto?: Keyword.get(opts, :auto, false),
      fetch: Keyword.get(opts, :fetch, &ModelListings.fetch/2),
      refresh_ms: Keyword.get(opts, :refresh_interval_ms, @refresh_ms),
      check_ms: Keyword.get(opts, :config_interval_ms, @config_check_ms)
    }

    state = state |> reload_config() |> publish() |> schedule_check()
    {:ok, schedule_refresh(state, 0)}
  end

  @impl true
  def handle_info({:refresh, token}, %{worker: nil, refresh_token: token} = state) do
    providers = if state.auto? and state.config.refresh?, do: enabled_providers(state), else: []

    if providers == [] do
      {:noreply, schedule_refresh(state)}
    else
      fetch = state.fetch
      config = state.provider_config

      worker =
        Task.Supervisor.async_nolink(state.task_sup, __MODULE__, :fetch_providers, [
          providers,
          fetch,
          config
        ])

      {:noreply, %{state | worker: worker}}
    end
  end

  @impl true
  def handle_info({ref, results}, %{worker: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    enabled = if state.config.refresh?, do: enabled_providers(state), else: []

    cached =
      Enum.reduce(results, state.cached, fn
        {provider, {:ok, rows}}, acc ->
          cond do
            provider not in enabled -> acc
            map_size(rows) == 0 -> Map.delete(acc, provider)
            true -> Map.put(acc, provider, rows)
          end

        _, acc ->
          acc
      end)

    dirty? = (state.cache_dirty? or cached != state.cached) and not save_cache(state.dir, cached)

    {:noreply,
     %{state | cached: cached, cache_dirty?: dirty?, worker: nil}
     |> publish()
     |> schedule_refresh()}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{worker: %{ref: ref}} = state) do
    {:noreply, %{state | worker: nil} |> schedule_refresh()}
  end

  @impl true
  def handle_info(:check_config, state) do
    next = state |> reload_config() |> schedule_check()

    if next.config != state.config do
      # An enable or provider-policy change need not wait for the next full TTL.
      next =
        if is_nil(next.worker) and next.config.refresh? and
             {next.config.refresh?, next.config.disabled} !=
               {state.config.refresh?, state.config.disabled} do
          schedule_refresh(next, 0)
        else
          next
        end

      {:noreply, publish(next)}
    else
      {:noreply, next}
    end
  end

  @impl true
  def handle_info({:EXIT, sup, reason}, %{owned_task_sup?: true, task_sup: sup} = state) do
    {:stop, {:task_supervisor_down, reason}, state}
  end

  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)
    if state.check_timer, do: Process.cancel_timer(state.check_timer)

    if state.worker do
      Process.demonitor(state.worker.ref, [:flush])
      _ = Task.shutdown(state.worker, :brutal_kill)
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

  defp schedule_check(state) do
    if state.check_timer, do: Process.cancel_timer(state.check_timer)
    timer = Process.send_after(self(), :check_config, state.check_ms)
    %{state | check_timer: timer}
  end

  defp schedule_refresh(state, delay \\ nil) do
    if state.refresh_timer, do: Process.cancel_timer(state.refresh_timer)
    token = make_ref()
    timer = Process.send_after(self(), {:refresh, token}, delay || state.refresh_ms)
    %{state | refresh_timer: timer, refresh_token: token}
  end

  defp enabled_providers(state), do: ModelListings.providers() -- state.config.disabled

  defp publish(state) do
    cached =
      if state.config.refresh?, do: Map.drop(state.cached, state.config.disabled), else: %{}

    :ets.insert(state.table, {:snapshot, cached, state.config.models})
    state
  end

  defp reload_config(state) do
    case read_config(state.dir) do
      {:ok, config} ->
        %{state | config: config, invalid_config?: false}

      {:error, _} ->
        unless state.invalid_config?,
          do: Logger.warning("Invalid H models.json; retaining previous settings")

        %{state | invalid_config?: true}
    end
  end

  defp read_config(dir) do
    case read_file(dir, @config_file) do
      {:error, :enoent} ->
        {:ok, @config_default}

      {:ok, %{"version" => 1} = doc} ->
        with true <- Map.keys(doc) -- ~w(version refresh disabled_providers models) == [],
             enabled when is_boolean(enabled) <- Map.get(doc, "refresh", true),
             {:ok, disabled} <- parse_disabled(Map.get(doc, "disabled_providers", [])),
             {:ok, models} <- parse_providers(Map.get(doc, "models", %{})) do
          {:ok, %{models: models, disabled: disabled, refresh?: enabled}}
        else
          _ -> {:error, :invalid_models_json}
        end

      _ ->
        {:error, :invalid_models_json}
    end
  end

  defp parse_disabled(ids) when is_list(ids) do
    providers = Enum.filter(@providers, &(Atom.to_string(&1) in ids))
    if length(ids) == length(providers), do: {:ok, providers}, else: :error
  end

  defp parse_disabled(_), do: :error

  defp save_cache(dir, cached) do
    body = JSON.encode!(%{"version" => 1, "providers" => cached})

    if byte_size(body) <= @max_file_bytes and
         H.Accounts.File.replace(dir, Path.join(dir, @cache_file), body) == :ok do
      true
    else
      Logger.warning("Could not save H's provider model cache")
      false
    end
  end

  defp read_cache(dir) do
    with {:ok, %{"version" => 1, "providers" => providers}} <- read_file(dir, @cache_file),
         {:ok, cached} <- parse_providers(providers) do
      cached
    else
      _ -> %{}
    end
  end

  defp read_file(dir, file) do
    path = Path.join(dir, file)

    with {:ok, %File.Stat{type: :regular, mode: mode, size: size}}
         when Bitwise.band(mode, 0o022) == 0 and size <= @max_file_bytes <- File.lstat(path),
         {:ok, body} when byte_size(body) <= @max_file_bytes <- File.read(path) do
      JSON.decode(body)
    end
  end

  defp parse_providers(raw) when is_map(raw) do
    Enum.reduce_while(raw, {:ok, %{}}, fn {key, rows}, {:ok, acc} ->
      with provider when not is_nil(provider) <-
             Enum.find(@providers, &(Atom.to_string(&1) == key)),
           {:ok, parsed} <- normalize_rows(rows, provider) do
        {:cont, {:ok, Map.put(acc, provider, parsed)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp parse_providers(_), do: :error

  defp normalize_rows(rows, provider) when is_list(rows) and length(rows) <= @max_rows do
    Enum.reduce_while(rows, {:ok, %{}}, fn
      %{"id" => id} = row, {:ok, acc} ->
        case normalize_row(id, Map.delete(row, "id"), provider) do
          {:ok, normalized} -> {:cont, {:ok, Map.put(acc, id, normalized)}}
          :error -> {:halt, :error}
        end

      _, _ ->
        {:halt, :error}
    end)
  end

  defp normalize_rows(rows, provider) when is_map(rows) and map_size(rows) <= @max_rows do
    Enum.reduce_while(rows, {:ok, %{}}, fn {id, row}, {:ok, acc} ->
      case normalize_row(id, row, provider) do
        {:ok, normalized} -> {:cont, {:ok, Map.put(acc, id, normalized)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp normalize_rows(_, _), do: :error

  defp normalize_row(id, row, provider) when is_binary(id) and is_map(row) do
    allowed =
      case provider do
        :openai_codex -> Keyword.delete(@fields, :thinking_types)
        :anthropic -> Keyword.delete(@fields, :responses_lite)
        _ -> Keyword.drop(@fields, [:responses_lite, :thinking_types])
      end

    with true <- Regex.match?(@model_id, id) and H.Credentials.sanitize(id) == id,
         true <- Map.keys(row) -- Enum.map(Keyword.keys(allowed), &Atom.to_string/1) == [],
         {:ok, fields} <- H.Schema.validate_map(row, allowed),
         true <- valid_name?(fields[:name]),
         true <-
           Enum.all?(Map.take(fields, @prices), fn {_, price} ->
             is_number(price) and price >= 0 and price <= 1_000_000
           end) do
      {:ok, Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end)}
    else
      _ -> :error
    end
  end

  defp normalize_row(_, _, _), do: :error

  defp valid_name?(nil), do: true

  defp valid_name?(name) do
    byte_size(name) <= 160 and String.valid?(name) and
      not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, name) and
      name == H.Credentials.sanitize(name)
  end
end
