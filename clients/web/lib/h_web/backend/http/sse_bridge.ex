defmodule HWeb.Backend.HTTP.SSEBridge do
  @moduledoc """
  Supervised SSE client bridge processes for `HWeb.Backend.HTTP`.

  Maintains one persistent HTTP/UDS `Req` SSE stream per `{:catalog, key}` or
  `{:conversation, sid, cid, key}` under `HWeb.Backend.HTTP.SSESupervisor` and
  fans out frames to subscribed LiveView processes:
    * `:catalog` -> `{:catalog_frame, seq, bin}`
    * `:conversation` -> `{:commit_frame, seq, bin}` and `{:ephemeral_frame, bin}`
  """

  use GenServer, restart: :temporary

  alias HWeb.Backend.HTTP

  def start_link(opts) when is_list(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Subscribes `subscriber_pid` to the catalog SSE bridge and returns the initial snapshot."
  def subscribe_catalog(cfg, subscriber_pid) when is_pid(subscriber_pid) do
    subscribe(:catalog, cfg, subscriber_pid, nil)
  end

  @doc "Unsubscribes `subscriber_pid` from the catalog SSE bridge."
  def unsubscribe_catalog(cfg, subscriber_pid) when is_pid(subscriber_pid) do
    unsubscribe({:catalog, bridge_key(cfg)}, cfg.sse_registry, subscriber_pid)
  end

  @doc "Subscribes `subscriber_pid` to a workbench SSE bridge and returns the initial snapshot."
  def subscribe_workbench(cfg, workbench_id, subscriber_pid)
      when is_binary(workbench_id) and is_pid(subscriber_pid) do
    subscribe({:workbench, workbench_id}, cfg, subscriber_pid, nil)
  end

  @doc "Unsubscribes `subscriber_pid` from a workbench SSE bridge."
  def unsubscribe_workbench(cfg, workbench_id, subscriber_pid)
      when is_binary(workbench_id) and is_pid(subscriber_pid) do
    unsubscribe({:workbench, workbench_id, bridge_key(cfg)}, cfg.sse_registry, subscriber_pid)
  end

  @doc "Subscribes `subscriber_pid` to a conversation SSE bridge and returns snapshot or replay."
  def subscribe_conversation(cfg, session_id, conversation_id, subscriber_pid, last_event_id)
      when is_pid(subscriber_pid) do
    subscribe(
      {:conversation, session_id, conversation_id},
      cfg,
      subscriber_pid,
      last_event_id
    )
  end

  @doc "Unsubscribes `subscriber_pid` from a conversation SSE bridge."
  def unsubscribe_conversation(cfg, session_id, conversation_id, subscriber_pid)
      when is_pid(subscriber_pid) do
    unsubscribe(
      {:conversation, session_id, conversation_id, bridge_key(cfg)},
      cfg.sse_registry,
      subscriber_pid
    )
  end

  @doc false
  def run_fresh_initial(%{
        bridge_pid: bridge_pid,
        op_ref: op_ref,
        cfg: cfg,
        topic: topic,
        parsed_last: parsed_last,
        fallback: fallback
      }) do
    payload =
      case fetch_fresh_initial(cfg, topic, parsed_last) do
        {:ok, fresh} -> fresh
        :error -> fallback
      end

    send(bridge_pid, {:fresh_initial_done, op_ref, payload})
  end

  # --- GenServer callbacks ---

  @impl true
  def init(opts) do
    topic = Keyword.fetch!(opts, :topic)
    reg_key = Keyword.fetch!(opts, :reg_key)
    cfg = Keyword.fetch!(opts, :cfg)

    case Registry.register(cfg.sse_registry, reg_key, nil) do
      {:ok, _owner} ->
        state = %{
          topic: topic,
          reg_key: reg_key,
          cfg: cfg,
          resp: nil,
          ref: nil,
          initial_timer: nil,
          open_error: nil,
          buffer: "",
          subscribers: %{},
          snapshot: nil,
          snapshot_seq: nil,
          ring_base_seq: nil,
          last_seq: nil,
          ring: [],
          subagent_wait_frame: nil,
          waiting_initials: [],
          pending_fresh_initials: %{}
        }

        {:ok, state, {:continue, :open_stream}}

      {:error, {:already_registered, pid}} ->
        {:stop, {:already_started, pid}}
    end
  end

  @impl true
  def handle_continue(:open_stream, state) do
    case open_stream(state) do
      {:ok, next_state} ->
        timer =
          Process.send_after(
            self(),
            :initial_snapshot_timeout,
            state.cfg.subscribe_timeout_ms
          )

        {:noreply, %{next_state | initial_timer: timer}}

      {:error, reason} ->
        Registry.unregister(state.cfg.sse_registry, state.reg_key)
        state = fail_waiting_initials(%{state | open_error: reason}, reason)
        send(self(), :stop_after_open_error)
        {:noreply, state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    state = cancel_initial_timer(state)
    state = fail_waiting_initials(state, :daemon_unavailable)
    _ = fail_pending_fresh_initials(state, :daemon_unavailable)

    if state.resp do
      Req.cancel_async_response(state.resp)
    end

    :ok
  end

  @impl true
  def handle_call(
        {:subscribe, _subscriber_pid, _last_event_id},
        _from,
        %{open_error: reason} = state
      )
      when not is_nil(reason) do
    {:reply, {:error, reason}, state}
  end

  @impl true
  def handle_call({:subscribe, subscriber_pid, last_event_id}, from, state) do
    state = add_subscriber(state, subscriber_pid)

    case initial_payload(state, last_event_id) do
      {:ready, payload} ->
        send_current_subagent_waits(state, subscriber_pid, payload, last_event_id)
        {:reply, {:ok, payload}, state}

      {:async_fresh, parsed_last, fallback} ->
        state =
          start_fresh_initial_worker(state, %{
            from: from,
            subscriber_pid: subscriber_pid,
            last_event_id: last_event_id,
            parsed_last: parsed_last,
            fallback: fallback
          })

        {:noreply, state}

      :wait ->
        waiters = [{from, subscriber_pid, last_event_id} | state.waiting_initials]
        {:noreply, %{state | waiting_initials: waiters}}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, subscriber_pid}, state) do
    state = drop_subscriber(state, subscriber_pid)

    if map_size(state.subscribers) == 0 do
      Registry.unregister(state.cfg.sse_registry, state.reg_key)
      {:stop, :normal, state}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:stop_after_open_error, state) do
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(:initial_snapshot_timeout, %{snapshot: nil} = state) do
    Registry.unregister(state.cfg.sse_registry, state.reg_key)
    state = fail_waiting_initials(%{state | initial_timer: nil}, :daemon_unavailable)
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(:initial_snapshot_timeout, state) do
    {:noreply, %{state | initial_timer: nil}}
  end

  @impl true
  def handle_info({:DOWN, mon_ref, :process, pid, _reason}, state) do
    cond do
      Map.get(state.subscribers, pid) == mon_ref ->
        state =
          %{state | subscribers: Map.delete(state.subscribers, pid)}
          |> prune_waiting_initials_for(pid)

        if map_size(state.subscribers) == 0 do
          Registry.unregister(state.cfg.sse_registry, state.reg_key)
          {:stop, :normal, state}
        else
          {:noreply, state}
        end

      Map.has_key?(state.pending_fresh_initials, mon_ref) ->
        {entry, pending} = Map.pop!(state.pending_fresh_initials, mon_ref)

        if Map.has_key?(state.subscribers, entry.subscriber_pid) do
          send_current_subagent_waits(
            state,
            entry.subscriber_pid,
            entry.fallback,
            entry.last_event_id
          )
        end

        GenServer.reply(entry.from, {:ok, entry.fallback})
        {:noreply, %{state | pending_fresh_initials: pending}}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:fresh_initial_done, op_ref, payload}, state) do
    case Enum.find(state.pending_fresh_initials, fn {_mon, entry} -> entry.op_ref == op_ref end) do
      {mon_ref, entry} ->
        Process.demonitor(mon_ref, [:flush])

        if Map.has_key?(state.subscribers, entry.subscriber_pid) do
          send_current_subagent_waits(state, entry.subscriber_pid, payload, entry.last_event_id)
        end

        GenServer.reply(entry.from, {:ok, payload})

        {:noreply,
         %{state | pending_fresh_initials: Map.delete(state.pending_fresh_initials, mon_ref)}}

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({ref, _} = msg, %{ref: ref, resp: resp} = state) when not is_nil(resp) do
    case Req.parse_message(resp, msg) do
      {:ok, parts} ->
        handle_stream_parts(parts, state)

      {:error, _reason} ->
        state = fail_waiting_initials(state, :daemon_unavailable)
        {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private helpers ---

  defp subscribe(topic, cfg, subscriber_pid, last_event_id, attempts \\ 2)

  defp subscribe(topic, cfg, subscriber_pid, last_event_id, attempts) when attempts > 0 do
    reg_key =
      case topic do
        :catalog -> {:catalog, bridge_key(cfg)}
        {:workbench, wb_id} -> {:workbench, wb_id, bridge_key(cfg)}
        {:conversation, sid, cid} -> {:conversation, sid, cid, bridge_key(cfg)}
      end

    with {:ok, bridge_pid} <- ensure_bridge(topic, reg_key, cfg) do
      try do
        GenServer.call(
          bridge_pid,
          {:subscribe, subscriber_pid, last_event_id},
          cfg.subscribe_timeout_ms
        )
      catch
        :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] ->
          subscribe(topic, cfg, subscriber_pid, last_event_id, attempts - 1)

        :exit, {:timeout, _} ->
          GenServer.cast(bridge_pid, {:unsubscribe, subscriber_pid})
          {:error, :daemon_unavailable}

        :exit, _ ->
          {:error, :daemon_unavailable}
      end
    end
  end

  defp subscribe(_topic, _cfg, _subscriber_pid, _last_event_id, 0) do
    {:error, :daemon_unavailable}
  end

  defp unsubscribe(reg_key, registry, subscriber_pid) do
    case Registry.lookup(registry, reg_key) do
      [{bridge_pid, _}] -> GenServer.cast(bridge_pid, {:unsubscribe, subscriber_pid})
      [] -> :ok
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp ensure_bridge(topic, reg_key, cfg) do
    case Registry.lookup(cfg.sse_registry, reg_key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        spec =
          {__MODULE__, topic: topic, reg_key: reg_key, cfg: cfg}

        case DynamicSupervisor.start_child(cfg.sse_sup, spec) do
          {:ok, pid} ->
            {:ok, pid}

          {:error, {:already_started, pid}} ->
            {:ok, pid}

          {:error, {:shutdown, reason}} ->
            {:error, reason}

          {:error, reason} ->
            {:error, reason}
        end
    end
  catch
    :exit, _ -> {:error, :daemon_unavailable}
  end

  defp bridge_key(cfg) do
    {cfg.unix_socket || cfg.base_url, cfg.host}
  end

  defp open_stream(state) do
    path = stream_path(state.topic)

    req_opts =
      HTTP.build_req_opts(state.cfg, path,
        into: :self,
        receive_timeout: :infinity
      )

    case Req.get(req_opts) do
      {:ok, %Req.Response{status: 200, body: %Req.Response.Async{ref: ref}} = resp} ->
        {:ok, %{state | resp: resp, ref: ref}}

      {:ok, %Req.Response{status: 404, body: %Req.Response.Async{}} = resp} ->
        Req.cancel_async_response(resp)
        {:error, :not_found}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: 422, body: %Req.Response.Async{}} = resp} ->
        Req.cancel_async_response(resp)
        {:error, {:bad_request, "invalid stream request"}}

      {:ok, %Req.Response{status: 422, body: body}} ->
        msg = if is_map(body), do: body["error"] || "bad request", else: "bad request"
        {:error, {:bad_request, msg}}

      {:ok, %Req.Response{status: _status, body: %Req.Response.Async{}} = resp} ->
        Req.cancel_async_response(resp)
        {:error, :daemon_unavailable}

      {:ok, %Req.Response{status: _status}} ->
        {:error, :daemon_unavailable}

      {:error, _reason} ->
        {:error, :daemon_unavailable}
    end
  end

  defp handle_stream_parts(parts, state) do
    Enum.reduce_while(parts, {:noreply, state}, fn
      {:data, chunk}, {:noreply, acc} ->
        {:cont, {:noreply, consume_chunk(acc, chunk)}}

      :done, {:noreply, acc} ->
        {:halt, {:stop, :normal, fail_waiting_initials(acc, :daemon_unavailable)}}

      _other, {:noreply, acc} ->
        {:cont, {:noreply, acc}}
    end)
  end

  defp consume_chunk(state, chunk) do
    {frames, rest} = split_frames(state.buffer <> chunk, [])
    state = %{state | buffer: rest}
    Enum.reduce(frames, state, &apply_sse_frame(&2, &1))
  end

  defp split_frames(buffer, acc) do
    case :binary.split(buffer, "\n\n") do
      [raw_frame, rest] ->
        split_frames(rest, [raw_frame | acc])

      [_incomplete] ->
        {Enum.reverse(acc), buffer}
    end
  end

  defp apply_sse_frame(state, raw_frame) do
    parsed = parse_sse_frame(raw_frame)

    case parsed do
      %{event: "snapshot", id: id_str, data: bin} when is_binary(bin) and bin != "" ->
        seq = parse_int(id_str) || 0

        state =
          state
          |> cancel_initial_timer()
          |> Map.merge(%{
            snapshot: bin,
            snapshot_seq: seq,
            ring_base_seq: seq,
            last_seq: seq,
            ring: [],
            subagent_wait_frame: nil
          })

        maybe_reply_waiting_initial(state)

      %{event: "catalog", id: id_str, data: bin}
      when state.topic == :catalog and is_binary(bin) and bin != "" ->
        seq = parse_int(id_str) || (state.last_seq || 0) + 1
        broadcast(state, {:catalog_frame, seq, bin})
        %{state | last_seq: seq}

      %{event: "workbench", id: id_str, data: bin}
      when is_tuple(state.topic) and elem(state.topic, 0) == :workbench and is_binary(bin) and
             bin != "" ->
        {:workbench, wb_id} = state.topic
        seq = parse_int(id_str) || (state.last_seq || 0) + 1
        broadcast(state, {:workbench_frame, wb_id, seq, bin})
        %{state | snapshot: bin, snapshot_seq: seq, last_seq: seq}

      %{event: "commit", id: id_str, data: bin} when is_binary(bin) and bin != "" ->
        seq = parse_int(id_str) || (state.last_seq || 0) + 1
        {kept, evicted} = Enum.split(state.ring, 63)
        ring = [{seq, bin} | kept]

        ring_base_seq =
          case evicted do
            [{evicted_seq, _} | _] -> max(state.ring_base_seq || 0, evicted_seq)
            [] -> state.ring_base_seq || state.snapshot_seq || 0
          end

        broadcast(state, {:commit_frame, seq, bin})

        %{
          state
          | last_seq: seq,
            ring: ring,
            ring_base_seq: ring_base_seq,
            subagent_wait_frame: nil
        }

      %{event: "ephemeral", data: bin} when is_binary(bin) and bin != "" ->
        broadcast(state, {:ephemeral_frame, bin})

        # Unlike text deltas, this is a complete replacement of a runtime
        # view. A second subscriber at the same cursor needs the latest one.
        if String.contains?(bin, ~s("subagent_waits")) do
          case JSON.decode(bin) do
            {:ok,
             %{"base_seq" => seq, "doc_ops" => %{"live" => [["set", ["subagent_waits"], waits]]}}}
            when seq == state.last_seq and is_map(waits) ->
              %{state | subagent_wait_frame: {seq, bin}}

            _ ->
              state
          end
        else
          state
        end

      _ ->
        state
    end
  end

  defp cancel_initial_timer(%{initial_timer: nil} = state), do: state

  defp cancel_initial_timer(%{initial_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | initial_timer: nil}
  end

  defp fail_pending_fresh_initials(%{pending_fresh_initials: pending} = state, reason) do
    Enum.each(pending, fn {mon_ref, %{pid: pid, from: from}} ->
      Process.demonitor(mon_ref, [:flush])
      Process.exit(pid, :kill)
      GenServer.reply(from, {:error, reason})
    end)

    %{state | pending_fresh_initials: %{}}
  end

  defp fail_waiting_initials(%{waiting_initials: []} = state, _reason), do: state

  defp fail_waiting_initials(%{waiting_initials: waiters} = state, reason) do
    Enum.each(Enum.reverse(waiters), fn {from, _pid, _last_event_id} ->
      GenServer.reply(from, {:error, reason})
    end)

    %{state | waiting_initials: []}
  end

  defp maybe_reply_waiting_initial(%{waiting_initials: []} = state), do: state

  defp maybe_reply_waiting_initial(%{waiting_initials: waiters} = state) do
    {still_waiting, next_state} =
      waiters
      |> Enum.reverse()
      |> Enum.reduce({[], %{state | waiting_initials: []}}, fn {from, pid, last_event_id} = waiter,
                                                               {acc, cur_state} ->
        case initial_payload(cur_state, last_event_id) do
          {:ready, payload} ->
            send_current_subagent_waits(cur_state, pid, payload, last_event_id)
            GenServer.reply(from, {:ok, payload})
            {acc, cur_state}

          {:async_fresh, parsed_last, fallback} ->
            next_cur =
              start_fresh_initial_worker(cur_state, %{
                from: from,
                subscriber_pid: pid,
                last_event_id: last_event_id,
                parsed_last: parsed_last,
                fallback: fallback
              })

            {acc, next_cur}

          :wait ->
            {[waiter | acc], cur_state}
        end
      end)

    %{next_state | waiting_initials: still_waiting}
  end

  defp send_current_subagent_waits(%{subagent_wait_frame: {seq, bin}}, pid, initial, cursor) do
    base_seq =
      case initial do
        {:snapshot, base, _} ->
          base

        {:replay, frames} ->
          case List.last(frames) do
            {base, _} -> base
            nil -> parse_int(cursor)
          end
      end

    if seq == base_seq, do: send(pid, {:ephemeral_frame, bin})
  end

  defp send_current_subagent_waits(_, _pid, _initial, _cursor), do: :ok

  defp initial_payload(%{snapshot: nil}, _last_event_id), do: :wait

  defp initial_payload(
         %{topic: {:workbench, _wb_id}, snapshot: bin, snapshot_seq: seq},
         _last_event_id
       ) do
    {:ready, {:snapshot, seq, bin}}
  end

  defp initial_payload(
         %{topic: :catalog, snapshot: bin, snapshot_seq: seq} = state,
         _last_event_id
       ) do
    if state.last_seq && state.last_seq > seq do
      {:async_fresh, nil, {:snapshot, seq, bin}}
    else
      {:ready, {:snapshot, seq, bin}}
    end
  end

  defp initial_payload(
         %{
           snapshot: bin,
           snapshot_seq: snap_seq,
           ring_base_seq: ring_base_seq,
           last_seq: last_seq,
           ring: ring
         },
         last_event_id
       ) do
    parsed_last = parse_int(last_event_id)
    min_replay_seq = ring_base_seq || snap_seq

    cond do
      is_integer(parsed_last) and parsed_last >= min_replay_seq and parsed_last <= last_seq ->
        missed =
          ring
          |> Enum.reverse()
          |> Enum.filter(fn {seq, _bin} -> seq > parsed_last end)

        {:ready, {:replay, missed}}

      ring == [] ->
        {:ready, {:snapshot, snap_seq, bin}}

      true ->
        # A second subscriber joined after commits arrived on this bridge.
        # Fetch an up-to-date snapshot/replay in a supervised worker so live SSE
        # fan-out on this bridge never stalls.
        {:async_fresh, parsed_last, {:snapshot, snap_seq, bin}}
    end
  end

  defp start_fresh_initial_worker(state, %{
         from: from,
         subscriber_pid: subscriber_pid,
         last_event_id: last_event_id,
         parsed_last: parsed_last,
         fallback: fallback
       }) do
    op_ref = make_ref()

    request = %{
      bridge_pid: self(),
      op_ref: op_ref,
      cfg: state.cfg,
      topic: state.topic,
      parsed_last: parsed_last,
      fallback: fallback
    }

    {pid, mon_ref} = spawn_fresh_initial_worker(request)

    entry = %{
      op_ref: op_ref,
      pid: pid,
      from: from,
      subscriber_pid: subscriber_pid,
      last_event_id: last_event_id,
      fallback: fallback
    }

    %{state | pending_fresh_initials: Map.put(state.pending_fresh_initials, mon_ref, entry)}
  end

  defp spawn_fresh_initial_worker(request) do
    args = [request]

    if Process.whereis(HWeb.TaskSupervisor) != nil do
      case Task.Supervisor.start_child(
             HWeb.TaskSupervisor,
             __MODULE__,
             :run_fresh_initial,
             args
           ) do
        {:ok, pid} -> {pid, Process.monitor(pid)}
        _ -> :erlang.spawn_opt(__MODULE__, :run_fresh_initial, args, [:monitor])
      end
    else
      :erlang.spawn_opt(__MODULE__, :run_fresh_initial, args, [:monitor])
    end
  catch
    :exit, _ ->
      :erlang.spawn_opt(__MODULE__, :run_fresh_initial, [request], [:monitor])
  end

  defp fetch_fresh_initial(cfg, topic, last_event_id) do
    path =
      if is_integer(last_event_id) do
        stream_path(topic) <> "?last_event_id=#{last_event_id}"
      else
        stream_path(topic)
      end

    req_opts = HTTP.build_req_opts(cfg, path, into: :self, receive_timeout: :infinity)

    case Req.get(req_opts) do
      {:ok, %Req.Response{status: 200, body: %Req.Response.Async{ref: ref}} = resp} ->
        try do
          read_one_initial(resp, ref, "", cfg.subscribe_timeout_ms)
        after
          Req.cancel_async_response(resp)
        end

      {:ok, %Req.Response{body: %Req.Response.Async{}} = resp} ->
        Req.cancel_async_response(resp)
        :error

      _ ->
        :error
    end
  end

  defp read_one_initial(resp, ref, buffer, timeout_ms) do
    receive do
      {^ref, _} = msg ->
        case Req.parse_message(resp, msg) do
          {:ok, parts} ->
            chunks =
              for {:data, chunk} <- parts, is_binary(chunk) and chunk != "", do: chunk

            next_buf = IO.iodata_to_binary([buffer | chunks])
            {frames, rest} = split_frames(next_buf, [])

            case extract_initial_from_frames(frames) do
              {:ok, payload} -> {:ok, payload}
              :none -> read_one_initial(resp, ref, rest, timeout_ms)
            end

          {:error, _} ->
            :error
        end
    after
      timeout_ms -> :error
    end
  end

  defp extract_initial_from_frames([]), do: :none

  defp extract_initial_from_frames(frames) do
    parsed = Enum.map(frames, &parse_sse_frame/1)

    case Enum.find(parsed, &(&1.event == "snapshot" and &1.data != "")) do
      %{id: id_str, data: bin} ->
        {:ok, {:snapshot, parse_int(id_str) || 0, bin}}

      nil ->
        commits =
          for %{event: "commit", id: id_str, data: bin} <- parsed,
              seq = parse_int(id_str),
              not is_nil(seq) and bin != "" do
            {seq, bin}
          end

        if commits != [], do: {:ok, {:replay, commits}}, else: :none
    end
  end

  defp broadcast(state, message) do
    for {pid, _ref} <- state.subscribers do
      send(pid, message)
    end
  end

  defp add_subscriber(state, pid) do
    if Map.has_key?(state.subscribers, pid) do
      state
    else
      ref = Process.monitor(pid)
      %{state | subscribers: Map.put(state.subscribers, pid, ref)}
    end
  end

  defp drop_subscriber(state, pid) do
    case Map.pop(state.subscribers, pid) do
      {nil, _} ->
        prune_waiting_initials_for(state, pid)

      {ref, rest} ->
        Process.demonitor(ref, [:flush])
        prune_waiting_initials_for(%{state | subscribers: rest}, pid)
    end
  end

  defp prune_waiting_initials_for(%{waiting_initials: []} = state, _pid), do: state

  defp prune_waiting_initials_for(%{waiting_initials: waiters} = state, pid) do
    filtered =
      Enum.reject(waiters, fn {_from, waiter_pid, _last_event_id} -> waiter_pid == pid end)

    %{state | waiting_initials: filtered}
  end

  defp stream_path(:catalog), do: "/api/v1/sessions/events"

  defp stream_path({:workbench, wb_id}) do
    "/api/v1/workbenches/#{URI.encode(wb_id)}/events"
  end

  defp stream_path({:conversation, sid, cid}) do
    "/api/v1/sessions/#{URI.encode(sid)}/conversations/#{URI.encode(to_string(cid))}/events"
  end

  defp parse_sse_frame(raw_frame) do
    lines = String.split(raw_frame, "\n")

    parsed =
      Enum.reduce(lines, %{id: nil, event: nil, data_lines: []}, fn line, acc ->
        cond do
          String.starts_with?(line, "id:") ->
            %{acc | id: line |> String.trim_leading("id:") |> String.trim_leading()}

          String.starts_with?(line, "event:") ->
            %{acc | event: line |> String.trim_leading("event:") |> String.trim_leading()}

          String.starts_with?(line, "data:") ->
            d = line |> String.trim_leading("data:") |> String.trim_leading()
            %{acc | data_lines: [d | acc.data_lines]}

          true ->
            acc
        end
      end)

    %{
      id: parsed.id,
      event: parsed.event,
      data: parsed.data_lines |> Enum.reverse() |> Enum.join("\n")
    }
  end

  defp parse_int(val) when is_integer(val) and val >= 0, do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_int(_), do: nil
end
