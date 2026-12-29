defmodule H.Test.CodeModeVmWrite do
  @moduledoc false
  @behaviour H.Tool

  def name, do: "write"
  def description, do: "Append an observable effect, then withhold its result until released."
  def parameters_schema, do: H.Tools.Write.parameters_schema()
  def replay, do: :unsafe
  def mutating?, do: true

  def execute(args, context) do
    path = Path.join(H.ExecutionEnv.cwd(context.env), args["path"])
    {:ok, file} = :file.open(path, [:append, :binary, :raw])

    try do
      :ok = :file.write(file, args["content"])
      :ok = :file.datasync(file)
    after
      :file.close(file)
    end

    [{observer, _}] = Registry.lookup(H.CodeMode.VmTestObservers, context.session_id)
    send(observer, {:effect_written, context.session_id, args["path"], self()})

    receive do
      :finish -> {:ok, H.Tools.Code.output(%{"written" => true})}
    end
  end
end
