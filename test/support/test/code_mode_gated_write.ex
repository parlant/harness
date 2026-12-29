defmodule H.Test.CodeModeGatedWrite do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "gated_write"

  @impl true
  def code_mode do
    %{id: "test.gated_write", summary: "Controlled observable write fixture.", version: 1}
  end

  @impl true
  def description, do: "Controlled ambiguous write fixture."

  @impl true
  def parameters_schema, do: H.Tools.Write.parameters_schema()

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: true

  @impl true
  def execute(args, context) do
    path = Path.join(H.ExecutionEnv.cwd(context.env), args["path"])
    [{observer, _}] = Registry.lookup(H.CodeMode.TestObservers, context.session_id)
    File.write!(path, args["content"], [:append])
    send(observer, {:effect_written, self()})

    receive do
      :finish -> {:ok, H.Tools.Code.output(%{"written" => true})}
    end
  end
end
