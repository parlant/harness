defmodule H.Test.CodeModeVmWrite do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "vm_write"

  @impl true
  def code_mode do
    %{id: "test.vm_write", summary: "Controlled observable write fixture.", version: 1}
  end

  @impl true
  def description, do: "Append an observable effect, then withhold its result until released."

  @impl true
  def parameters_schema, do: H.Tools.Write.parameters_schema()

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: true

  @impl true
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
