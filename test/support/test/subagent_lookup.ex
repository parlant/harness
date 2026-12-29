defmodule H.Test.SubagentLookup do
  @moduledoc false
  use GenServer

  def start_link(opts) do
    name = {:via, Registry, {opts[:registry], {:session, opts[:session_id]}}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts), do: {:ok, Map.new(opts)}

  @impl true
  def handle_call({:get_submission_outcome, _request_id, nil}, _from, state) do
    {:reply, {:error, state.reason}, state}
  end

  @impl true
  def handle_call(request, _from, state) do
    send(state.observer, {:unexpected_child_call, request})
    {:reply, {:error, :unexpected_child_call}, state}
  end
end
