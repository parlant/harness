defmodule H.Workbench do
  @moduledoc """
  Standalone daemon-managed dynamic workbench service.

  Persists the primary `"default"` workbench configuration atomically in
  `<data_dir>/workbench.json` (like general settings) while managing multiple
  concurrent open live workbench instances in memory across browser tabs.

  Broadcasts live `{:workbench_frame, workbench_id, seq, json_bin}` events on
  `H.PubSub` under topic `{:workbench, workbench_id}`.
  """

  use GenServer

  alias H.{Schema, WorkspacePresets}
  alias H.Storage.File.Migration
  alias H.Workbench.Store

  @default_name __MODULE__
  @default_pubsub H.PubSub
  @max_ephemeral_instances 128

  @doc "Starts the standalone workbench `GenServer`."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ [])

  def start_link(opts) when is_list(opts) do
    name = Keyword.get(opts, :name, @default_name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Fetches the wire representation of `workbench_id` (creating/cloning an ephemeral instance when absent)."
  @spec get_workbench(term(), keyword()) ::
          {:ok, map()} | {:error, {:bad_request, String.t()} | :workbench_unavailable}
  def get_workbench(workbench_id \\ "default", opts \\ [])

  def get_workbench(workbench_id, opts) when is_list(opts) do
    with {:ok, id} <- Store.validate_id(workbench_id),
         {:ok, server} <- resolve_server(opts) do
      GenServer.call(server, {:get_workbench, id})
    end
  catch
    :exit, _ -> {:error, :workbench_unavailable}
  end

  @doc "Opens or clones a workbench instance (optionally binding `{session_id, conversation_id}`)."
  @spec open_workbench(map(), keyword()) ::
          {:ok, map()} | {:error, {:bad_request, String.t()} | :workbench_unavailable}
  def open_workbench(params \\ %{}, opts \\ [])

  def open_workbench(params, opts) when is_map(params) and is_list(opts) do
    with {:ok, parsed} <- validate_open_params(params),
         {:ok, server} <- resolve_server(opts) do
      GenServer.call(server, {:open_workbench, parsed})
    end
  catch
    :exit, _ -> {:error, :workbench_unavailable}
  end

  def open_workbench(_params, _opts), do: {:error, {:bad_request, "expected a map"}}

  @doc "Applies a layout, preset, or session-binding action to `workbench_id`."
  @spec apply_action(term(), map(), keyword()) ::
          {:ok, map()}
          | {:error, {:bad_request, String.t()} | :not_found | :workbench_unavailable}
  def apply_action(workbench_id, action_args, opts \\ [])

  def apply_action(workbench_id, action_args, opts)
      when is_map(action_args) and is_list(opts) do
    with {:ok, id} <- Store.validate_id(workbench_id),
         {:ok, server} <- resolve_server(opts) do
      GenServer.call(server, {:apply_action, id, action_args})
    end
  catch
    :exit, _ -> {:error, :workbench_unavailable}
  end

  def apply_action(_workbench_id, _action_args, _opts),
    do: {:error, {:bad_request, "workbench action must be a map"}}

  @doc """
  Subscribes `subscriber_pid` to `{:workbench, workbench_id}` on `H.PubSub` and
  returns `{:ok, {:snapshot, seq, json_bin}}`.
  """
  @spec subscribe(term(), pid(), keyword()) ::
          {:ok, {:snapshot, non_neg_integer(), binary()}}
          | {:error, {:bad_request, String.t()} | :workbench_unavailable}
  def subscribe(workbench_id, subscriber_pid, opts \\ [])

  def subscribe(workbench_id, subscriber_pid, opts)
      when is_pid(subscriber_pid) and is_list(opts) do
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    with {:ok, id} <- Store.validate_id(workbench_id),
         {:ok, server} <- resolve_server(opts) do
      topic = {:workbench, id}
      newly_registered? = maybe_register_pubsub(pubsub, subscriber_pid, topic)

      try do
        GenServer.call(server, {:snapshot, id})
      catch
        :exit, _ ->
          if newly_registered?, do: maybe_unregister_pubsub(pubsub, topic)
          {:error, :workbench_unavailable}
      end
    end
  end

  @doc "Unsubscribes the calling process from `{:workbench, workbench_id}` on `H.PubSub`."
  @spec unsubscribe(term(), keyword()) :: :ok
  def unsubscribe(workbench_id, opts \\ [])

  def unsubscribe(workbench_id, opts) when is_list(opts) do
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)

    case Store.validate_id(workbench_id) do
      {:ok, id} -> maybe_unregister_pubsub(pubsub, {:workbench, id})
      _ -> :ok
    end

    :ok
  end

  @doc """
  Executes a `H.Tools.Workspace` operation (`get`, `open_pane`, `close_pane`,
  `arrange`) targeting the open workbench instance tracking `session_id` (or
  `"default"` when no open tab is tracking `session_id`).
  """
  @spec execute_tool(GenServer.server(), map()) ::
          {:ok, map()} | {:error, String.t(), String.t()}
  def execute_tool(server, request) when is_map(request) do
    GenServer.call(server, {:execute_tool, request}, 30_000)
  end

  # GenServer callbacks

  @impl true
  def init(opts) do
    data_dir = Keyword.get(opts, :data_dir)
    pubsub = Keyword.get(opts, :pubsub, @default_pubsub)
    migrate? = Keyword.get(opts, :migrate_sessions, true)

    migrated_layout =
      if migrate? and is_binary(data_dir) do
        {:ok, %{extracted_layout: layout}} = Migration.purge_legacy_workspace_docs(data_dir)
        layout
      else
        nil
      end

    default_instance = Store.load_default(data_dir, migrated_layout)

    {:ok,
     %{
       data_dir: data_dir,
       pubsub: pubsub,
       instances: %{"default" => default_instance},
       lru_ids: []
     }}
  end

  @impl true
  def handle_call({:get_workbench, id}, _from, state) do
    {instance, next_state} = fetch_or_create_instance(state, id, "default")
    {:reply, {:ok, Store.to_wire(instance)}, next_state}
  end

  @impl true
  def handle_call({:snapshot, id}, _from, state) do
    {instance, next_state} = fetch_or_create_instance(state, id, "default")
    frame_bin = Store.encode_frame(instance, "snapshot")
    {:reply, {:ok, {:snapshot, instance.seq, frame_bin}}, next_state}
  end

  @impl true
  def handle_call({:open_workbench, parsed}, _from, state) do
    id = parsed.workbench_id || mint_workbench_id()
    source_id = parsed.source_id || "default"
    {instance, state} = fetch_or_create_instance(state, id, source_id)

    case maybe_bind_open_session(instance, parsed, state) do
      {:ok, next_instance, changed?} ->
        state = put_and_sync_instance(state, next_instance, changed?)
        {:reply, {:ok, Store.to_wire(next_instance)}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_call({:apply_action, id, action_args}, _from, state) do
    {instance, state} = fetch_or_create_instance(state, id, "default")

    case Store.apply_action(instance, action_args, data_dir: state.data_dir) do
      {:ok, next_instance, changed?} ->
        state = put_and_sync_instance(state, next_instance, changed?)
        {:reply, {:ok, Store.to_wire(next_instance)}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  @impl true
  def handle_call({:execute_tool, request}, _from, state) do
    target_id = resolve_tool_workbench_id(state, request)
    {instance, state} = fetch_or_create_instance(state, target_id, "default")
    {reply, next_state} = run_tool_operation(request, instance, state)
    {:reply, reply, next_state}
  end

  # Private instance & broadcast helpers

  defp resolve_server(opts) do
    case Keyword.get(opts, :workbench, @default_name) do
      nil ->
        {:error, :workbench_unavailable}

      pid when is_pid(pid) ->
        {:ok, pid}

      name when is_atom(name) ->
        if Process.whereis(name), do: {:ok, name}, else: {:error, :workbench_unavailable}

      other ->
        {:ok, other}
    end
  end

  defp validate_open_params(params) do
    case Schema.validate_map(params, [
           {:workbench_id, :string, nullable: true, default: nil},
           {:source_id, :string, nullable: true, default: nil},
           {:session_id, :session_id, nullable: true, default: nil},
           {:conversation_id, :any, default: nil},
           {:preserve_settings_focus, :boolean, default: true}
         ]) do
      {:ok, parsed} ->
        with :ok <- validate_optional_wb_id(parsed.workbench_id),
             :ok <- validate_optional_wb_id(parsed.source_id) do
          {:ok, parsed}
        end

      {:error, reason} ->
        {:error, {:bad_request, reason}}
    end
  end

  defp validate_optional_wb_id(nil), do: :ok

  defp validate_optional_wb_id(id) do
    case Store.validate_id(id) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_bind_open_session(instance, %{session_id: sid} = parsed, state)
       when is_binary(sid) and sid != "" do
    Store.bind_session(instance, sid, parsed.conversation_id,
      data_dir: state.data_dir,
      preserve_settings_focus: parsed.preserve_settings_focus
    )
  end

  defp maybe_bind_open_session(instance, _parsed, _state), do: {:ok, instance, false}

  defp fetch_or_create_instance(state, id, source_id) do
    case Map.fetch(state.instances, id) do
      {:ok, existing} ->
        {existing, touch_lru(state, id)}

      :error ->
        source = Map.get(state.instances, source_id) || Map.fetch!(state.instances, "default")
        cloned = Store.clone_instance(source, id)
        next_state = state |> put_instance_in_memory(cloned) |> evict_excess_instances()
        {cloned, next_state}
    end
  end

  defp put_and_sync_instance(state, instance, false) do
    put_instance_in_memory(state, instance)
  end

  defp put_and_sync_instance(state, instance, true) do
    state = put_instance_in_memory(state, instance)
    state = sync_default_from_update(state, instance)
    broadcast_update(state.pubsub, instance)
    state
  end

  defp sync_default_from_update(state, %{id: "default"} = default_instance) do
    _ = Store.persist_default(state.data_dir, default_instance)
    state
  end

  defp sync_default_from_update(state, updated_other) do
    # Save latest layout preferences to <data_dir>/workbench.json without
    # clobbering any currently connected "default" browser tab subscribers!
    if subscriber_count(state.pubsub, {:workbench, "default"}) == 0 do
      current_default = Map.fetch!(state.instances, "default")

      synced_default = %{
        current_default
        | seq: current_default.seq + 1,
          active_session_id: updated_other.active_session_id,
          active_conversation_id: updated_other.active_conversation_id,
          layout: updated_other.layout,
          persisted?: true,
          updated_at: updated_other.updated_at
      }

      _ = Store.persist_default(state.data_dir, synced_default)
      %{state | instances: Map.put(state.instances, "default", synced_default)}
    else
      state
    end
  end

  defp put_instance_in_memory(state, %{id: id} = instance) do
    state
    |> Map.put(:instances, Map.put(state.instances, id, instance))
    |> touch_lru(id)
  end

  defp touch_lru(state, "default"), do: state

  defp touch_lru(state, id) do
    next_lru = [id | List.delete(state.lru_ids, id)]
    %{state | lru_ids: next_lru}
  end

  defp evict_excess_instances(state) do
    if length(state.lru_ids) <= @max_ephemeral_instances do
      state
    else
      evict_unsubscribed_tail(state)
    end
  end

  defp evict_unsubscribed_tail(state) do
    excess = length(state.lru_ids) - @max_ephemeral_instances

    {kept_rev, dropped} =
      state.lru_ids
      |> Enum.reverse()
      |> Enum.reduce({[], []}, fn id, {keep, drop} ->
        if length(drop) < excess and subscriber_count(state.pubsub, {:workbench, id}) == 0 do
          {keep, [id | drop]}
        else
          {[id | keep], drop}
        end
      end)

    %{
      state
      | instances: Map.drop(state.instances, dropped),
        lru_ids: kept_rev
    }
  end

  defp resolve_tool_workbench_id(state, request) do
    explicit_wb = Map.get(request, :workbench_id)
    sid = Map.get(request, :session_id)

    raw_cid =
      case Map.get(request, :conversation_id) do
        c when is_integer(c) and c > 0 -> Integer.to_string(c)
        c when is_binary(c) and c != "" -> c
        _ -> nil
      end

    cond do
      is_binary(explicit_wb) and Store.valid_id?(explicit_wb) ->
        explicit_wb

      is_binary(sid) and sid != "" ->
        pick_best_instance_for_session(state, sid, raw_cid)

      true ->
        "default"
    end
  end

  defp pick_best_instance_for_session(state, sid, cid) do
    ordered_ids = Enum.uniq(state.lru_ids ++ ["default"])

    scored =
      Enum.flat_map(ordered_ids, fn id ->
        case Map.get(state.instances, id) do
          nil ->
            []

          inst ->
            subs = subscriber_count(state.pubsub, {:workbench, id})

            case Store.matches_session?(inst, sid, cid) do
              :exact -> [{if(subs > 0, do: 4, else: 2), inst.updated_at, id}]
              :session -> [{if(subs > 0, do: 3, else: 1), inst.updated_at, id}]
              :none -> []
            end
        end
      end)

    case Enum.sort_by(scored, fn {rank, updated_at, _id} -> {rank, updated_at} end, :desc) do
      [{_rank, _ts, best_id} | _] -> best_id
      [] -> "default"
    end
  end

  defp run_tool_operation(%{op: "get"}, instance, state) do
    {:ok, %{default_preset_id: default_id, presets: presets}} =
      WorkspacePresets.list_presets(data_dir: state.data_dir)

    preset_summaries =
      Enum.map(presets, fn p ->
        %{"id" => p["id"], "name" => p["name"], "builtin" => p["builtin"] == true}
      end)

    reply =
      {:ok,
       %{
         "workbench_id" => instance.id,
         "workspace" => instance.layout,
         "default_preset_id" => default_id,
         "presets" => preset_summaries
       }}

    {reply, state}
  end

  defp run_tool_operation(%{action_args: action_args}, instance, state)
       when is_map(action_args) do
    case Store.apply_action(instance, action_args, data_dir: state.data_dir) do
      {:ok, next_instance, changed?} ->
        next_state = put_and_sync_instance(state, next_instance, changed?)

        {{:ok,
          %{
            "workbench_id" => next_instance.id,
            "workspace" => next_instance.layout
          }}, next_state}

      {:error, :not_found} ->
        {{:error, "preset_not_found", "Workspace preset not found."}, state}

      {:error, {:bad_request, reason}} ->
        {{:error, "invalid_layout_action", reason}, state}
    end
  end

  defp run_tool_operation(_other, _instance, state) do
    {{:error, "invalid_arguments", "Invalid workspace tool request."}, state}
  end

  defp mint_workbench_id do
    "wb-" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
  end

  defp broadcast_update(pubsub, instance) do
    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      frame_bin = Store.encode_frame(instance, "update")
      msg = {:workbench_frame, instance.id, instance.seq, frame_bin}

      Registry.dispatch(pubsub, {:workbench, instance.id}, fn entries ->
        for {pid, _} <- entries, do: send(pid, msg)
      end)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp subscriber_count(pubsub, topic) do
    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      length(Registry.lookup(pubsub, topic))
    else
      0
    end
  rescue
    ArgumentError -> 0
  end

  defp maybe_register_pubsub(pubsub, subscriber_pid, topic) do
    if subscriber_pid == self() and not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      already? =
        pubsub
        |> Registry.lookup(topic)
        |> Enum.any?(fn {pid, _} -> pid == subscriber_pid end)

      if not already? do
        {:ok, _} = Registry.register(pubsub, topic, [])
        true
      else
        false
      end
    else
      false
    end
  rescue
    ArgumentError -> false
  end

  defp maybe_unregister_pubsub(pubsub, topic) do
    if not is_nil(pubsub) and Process.whereis(pubsub) != nil do
      Registry.unregister(pubsub, topic)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end
end
