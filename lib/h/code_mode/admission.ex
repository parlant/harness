defmodule H.CodeMode.Admission do
  @moduledoc """
  Bounded runner admission, independent of sessions and interpreter state.

  A slot is released on observed process exit. Lost owners and unconfirmed
  cleanup retain the slot through the runner's fixed watchdog plus grace; killing
  an evaluator worker is not itself proof the native process has exited.
  """
  use GenServer

  @cleanup_ms 125_000

  @doc "Starts the bounded Code Mode runner-admission server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Acquires an admission slot monitored against the calling process."
  @spec acquire(GenServer.server()) :: {:ok, reference()} | {:error, :busy | :unavailable}
  def acquire(server \\ __MODULE__) do
    GenServer.call(server, {:acquire, self()})
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Releases an admission slot immediately after a confirmed runner exit."
  @spec release(GenServer.server(), reference()) :: :ok
  def release(server, token), do: GenServer.cast(server, {:release, self(), token})

  @doc "Retains an unconfirmed runner slot across the watchdog cleanup grace window."
  @spec abandon(GenServer.server(), reference()) :: :ok
  def abandon(server, token), do: GenServer.cast(server, {:abandon, self(), token})

  @impl true
  def init(opts) do
    limit = Keyword.get(opts, :limit, 4)

    if is_integer(limit) and limit in 1..16,
      do: {:ok, %{limit: limit, slots: %{}}},
      else: {:stop, :invalid_runner_limit}
  end

  @impl true
  def handle_call({:acquire, owner}, _from, state) do
    if map_size(state.slots) >= state.limit do
      {:reply, {:error, :busy}, state}
    else
      token = Process.monitor(owner)
      {:reply, {:ok, token}, %{state | slots: Map.put(state.slots, token, owner)}}
    end
  end

  @impl true
  def handle_cast({:release, owner, token}, state) do
    if state.slots[token] == owner do
      Process.demonitor(token, [:flush])
      {:noreply, %{state | slots: Map.delete(state.slots, token)}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:abandon, owner, token}, state) do
    if state.slots[token] == owner, do: Process.send_after(self(), {:expired, token}, @cleanup_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, token, :process, _pid, _reason}, state) do
    if Map.has_key?(state.slots, token),
      do: Process.send_after(self(), {:expired, token}, @cleanup_ms)

    {:noreply, state}
  end

  @impl true
  def handle_info({:expired, token}, state) do
    Process.demonitor(token, [:flush])
    {:noreply, %{state | slots: Map.delete(state.slots, token)}}
  end
end
