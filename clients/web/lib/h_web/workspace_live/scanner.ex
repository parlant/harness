defmodule HWeb.WorkspaceLive.Scanner do
  @moduledoc """
  Bounded initial HTTP workspace browse and connected coalesced async scan
  streaming for `HWeb.WorkspaceLive`.
  """

  alias HWeb.Backend

  # Short initial budget during HTTP mount so fast local folders render on
  # first paint without ever blocking page load on a stalled mount or prompt.
  @initial_browse_budget_ms 150
  # Coalesce rapid scan frames in the async task to avoid multi-render thrash.
  @frame_coalesce_ms 16

  @doc "Builds a normalized `Backend.stream_workspace/2` query map."
  @spec build_query(String.t(), String.t() | nil) :: map()
  def build_query(env_id, path) when is_binary(env_id) do
    case non_empty(path) do
      nil -> %{"env_id" => env_id}
      trimmed -> %{"env_id" => env_id, "path" => trimmed}
    end
  end

  @doc """
  Runs a bounded 150ms synchronous workspace scan for disconnected HTTP mounts,
  returning `{:complete, frames, result}` or `{:partial, frames}`.
  """
  @spec browse_disconnected(map()) ::
          {:complete, [map()], :ok | :halt | {:error, term()}} | {:partial, [map()]}
  def browse_disconnected(query) when is_map(query) do
    parent = self()
    ref = make_ref()
    {pid, mon} = start_initial_browse_worker(query, parent, ref)
    deadline = System.monotonic_time(:millisecond) + @initial_browse_budget_ms

    try do
      collect_initial_frames(ref, mon, [], deadline)
    after
      Process.exit(pid, :kill)
      Process.demonitor(mon, [:flush])
      flush_tagged_messages(ref)
    end
  end

  @doc "Streams workspace scan frames to `view` in coalesced 16ms batches with backpressure."
  @spec stream_coalesced(map(), pid(), reference()) :: :ok | :halt | {:error, term()}
  def stream_coalesced(query, view, ref)
      when is_map(query) and is_pid(view) and is_reference(ref) do
    stream_ref = make_ref()

    {pid, mon} =
      :erlang.spawn_opt(__MODULE__, :run_stream_worker, [query, self(), stream_ref], [
        :link,
        :monitor
      ])

    ctx = %{view: view, ref: ref, worker: pid, mon: mon, stream_ref: stream_ref}
    now = System.monotonic_time(:millisecond)

    try do
      coalesce_loop(ctx, [], now)
    after
      Process.unlink(pid)
      Process.exit(pid, :kill)
      Process.demonitor(mon, [:flush])
      flush_tagged_messages(stream_ref)
    end
  end

  @doc false
  def run_initial_browse(query, parent, ref) do
    result =
      Backend.stream_workspace(query, fn frame ->
        send(parent, {ref, :frame, frame})
        :ok
      end)

    send(parent, {ref, :done, result})
  end

  @doc false
  def run_stream_worker(query, parent, stream_ref) do
    result =
      Backend.stream_workspace(query, fn frame ->
        send(parent, {stream_ref, :frame, frame})

        receive do
          {^stream_ref, :ack, decision} -> decision
        after
          5_000 -> :halt
        end
      end)

    send(parent, {stream_ref, :done, result})
  end

  defp coalesce_loop(
         %{view: view, ref: ref, worker: worker, mon: mon, stream_ref: stream_ref} = ctx,
         pending,
         last_flush_ms
       ) do
    receive do
      {^stream_ref, :frame, frame} ->
        next_pending = [frame | pending]
        now = System.monotonic_time(:millisecond)
        terminal? = frame.type in ["done", "error", "waiting"]

        if terminal? or now - last_flush_ms >= @frame_coalesce_ms do
          case deliver_frames(view, ref, Enum.reverse(next_pending)) do
            :ok ->
              send(worker, {stream_ref, :ack, :ok})
              coalesce_loop(ctx, [], now)

            :halt ->
              send(worker, {stream_ref, :ack, :halt})
              await_stream_done(mon, stream_ref)
          end
        else
          send(worker, {stream_ref, :ack, :ok})
          coalesce_loop(ctx, next_pending, last_flush_ms)
        end

      {^stream_ref, :done, result} ->
        maybe_deliver_remaining(view, ref, pending)
        result

      {:DOWN, ^mon, :process, _pid, _reason} ->
        maybe_deliver_remaining(view, ref, pending)
        {:error, :workspace_unavailable}
    end
  end

  defp await_stream_done(mon, stream_ref) do
    receive do
      {^stream_ref, :done, result} -> result
      {:DOWN, ^mon, :process, _pid, _reason} -> :halt
    after
      1_000 -> :halt
    end
  end

  defp maybe_deliver_remaining(_view, _ref, []), do: :ok

  defp maybe_deliver_remaining(view, ref, pending) do
    _ = deliver_frames(view, ref, Enum.reverse(pending))
    :ok
  end

  defp deliver_frames(view, ref, frames) do
    send(view, {:workspace_frames, ref, self(), frames})

    receive do
      {^ref, :received} -> :ok
    after
      5_000 -> :halt
    end
  end

  defp start_initial_browse_worker(query, parent, ref) do
    args = [query, parent, ref]

    try do
      if Process.whereis(HWeb.TaskSupervisor) != nil do
        case Task.Supervisor.start_child(
               HWeb.TaskSupervisor,
               __MODULE__,
               :run_initial_browse,
               args
             ) do
          {:ok, pid} -> {pid, Process.monitor(pid)}
          _ -> :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
        end
      else
        :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
      end
    catch
      :exit, _ -> :erlang.spawn_opt(__MODULE__, :run_initial_browse, args, [:monitor])
    end
  end

  defp collect_initial_frames(ref, mon, acc, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:partial, Enum.reverse(acc)}
    else
      receive do
        {^ref, :frame, frame} ->
          collect_initial_frames(ref, mon, [frame | acc], deadline)

        {^ref, :done, result} ->
          {:complete, Enum.reverse(acc), result}

        {:DOWN, ^mon, :process, _pid, _reason} ->
          {:partial, Enum.reverse(acc)}
      after
        remaining ->
          {:partial, Enum.reverse(acc)}
      end
    end
  end

  defp flush_tagged_messages(ref) do
    receive do
      {^ref, _, _} -> flush_tagged_messages(ref)
    after
      0 -> :ok
    end
  end

  defp non_empty(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil
end
