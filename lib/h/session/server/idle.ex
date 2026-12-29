defmodule H.Session.Server.Idle do
  @moduledoc false

  alias H.Session.Server.State

  @idle_timeout_ms :timer.minutes(5)

  # Arm only at a committed, quiescent boundary. A tagged message is needed
  # because a cancelled timer may already be in the mailbox.
  @spec idle_timeout(keyword(), module()) :: pos_integer() | nil
  def idle_timeout(opts, H.Storage.File) do
    # A remote/custom execution environment may not be re-bindable when a
    # viewer returns. Enable eviction only for the standard local host binding.
    if is_reference(opts[:idle_exit]) and opts[:env_id] == "host" and
         match?(
           {mod, _} when mod in [H.ExecutionEnv.Host, H.ExecutionEnv.Local],
           opts[:execution_env]
         ) do
      case Keyword.get(opts, :idle_session_timeout_ms, @idle_timeout_ms) do
        ms when is_integer(ms) and ms > 0 -> ms
        :infinity -> nil
        _ -> raise ArgumentError, "idle_session_timeout_ms must be positive or :infinity"
      end
    end
  end

  def idle_timeout(_opts, _storage_mod), do: nil

  @spec unloadable?(map()) :: boolean()
  def unloadable?(state) do
    state.idle_timeout_ms != nil and not state.storage_failed and not State.draining?(state) and
      map_size(state.workers) == 0 and map_size(state.wake_timers) == 0 and
      map_size(state.subagent_watches) == 0 and MapSet.size(state.wait_watches) == 0 and
      map_size(state.held_leases) == 0 and map_size(state.workspace_waits) == 0 and
      not State.session_active?(state) and
      Enum.all?(state.docs, fn {_cid, docs} -> docs["inbox"] == [] end) and
      Enum.all?(state.ephemeral, fn {_cid, eph} ->
        not eph.dirty and eph.pending_ops == [] and is_nil(eph.emit_timer) and
          is_nil(eph.flush_timer)
      end)
  end

  @spec update_idle_timer(map()) :: map()
  def update_idle_timer(%{idle_timeout_ms: nil} = state), do: state

  def update_idle_timer(state) do
    case {state.idle_timer, unloadable?(state)} do
      {nil, true} ->
        token = make_ref()
        timer = Process.send_after(self(), {:idle_timeout, token}, state.idle_timeout_ms)
        %{state | idle_timer: {timer, token}}

      {_, false} ->
        cancel_idle_timer(state)

      _ ->
        state
    end
  end

  @spec cancel_idle_timer(map()) :: map()
  def cancel_idle_timer(%{idle_timer: nil} = state), do: state

  def cancel_idle_timer(%{idle_timer: {timer, _}} = state) do
    Process.cancel_timer(timer)
    %{state | idle_timer: nil}
  end
end
