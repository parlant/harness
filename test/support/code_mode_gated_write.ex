defmodule H.Test.CodeModeGatedWrite do
  @moduledoc false
  @behaviour H.Tool
  def name, do: "write"
  def description, do: "Controlled ambiguous write fixture."
  def parameters_schema, do: H.Tools.Write.parameters_schema()
  def replay, do: :unsafe
  def mutating?, do: true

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
