defmodule H.Test.LiveSubagentTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "code"
  @impl true
  def description, do: "Gated live subagent adapter fixture"
  @impl true
  def parameters_schema, do: H.Tools.Code.parameters_schema()
  @impl true
  def replay, do: :unsafe
  @impl true
  def mutating?, do: false

  @impl true
  def execute(_args, context) do
    [{observer, _}] = Registry.lookup(H.Test.LiveSubagentObservers, context.session_id)
    send(observer, {:outer_ready, self()})

    receive do
      {:invoke, fun} -> fun.()
    end
  end
end
