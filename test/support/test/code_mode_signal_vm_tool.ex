defmodule H.Test.CodeModeSignalVmTool do
  @moduledoc false
  @behaviour H.Tool

  @impl true
  def name, do: "code"

  @impl true
  def description, do: "Consume one live signal and remain blocked on another until VM death."

  @impl true
  def parameters_schema, do: H.Tools.Code.parameters_schema()

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(_args, context) do
    # Appending durably on every execution makes any recovery replay observable,
    # even if it blocks waiting for the already-consumed first signal.
    path = Path.join(H.ExecutionEnv.cwd(context.env), "evaluator-runs")
    {:ok, file} = :file.open(path, [:append, :binary, :raw])

    try do
      :ok = :file.write(file, "run\n")
      :ok = :file.datasync(file)
    after
      :file.close(file)
    end

    [{observer, _}] = Registry.lookup(H.Test.SignalVmObservers, context.session_id)
    send(observer, {:evaluator_started, self()})
    {:ok, result} = context.code_mode_call.("signals.wait", %{"topic" => "consume"})
    send(observer, {:signal_observed, result, self()})
    context.code_mode_call.("signals.wait", %{"topic" => "pending"})
  end
end
