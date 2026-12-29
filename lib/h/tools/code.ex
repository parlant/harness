defmodule H.Tools.Code do
  @moduledoc """
  Bounded JavaScript preparation and reduction in the optional WASM runner.

  A returned plan is admitted by the coordinator, never executed by this worker.
  Interrupted source is not replayed. Host capabilities retain their existing
  execution-environment authority; WASM does not confine delegated host reads.
  """
  @behaviour H.Tool

  @doc "Default coordinator timeout for a single Code Mode runner invocation."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: 15_000

  @doc "Formats a successful JSON value into a `H.Tool.tool_output()` map."
  @spec output(term()) :: H.Tool.tool_output()
  def output(value) do
    %{
      content: [%{"type" => "text", "text" => JSON.encode!(value)}],
      details: %{"code_value" => value},
      is_error: false,
      diagnostic: nil
    }
  end

  @doc "Formats a structured diagnostic code and message into an error `H.Tool.tool_output()` map."
  @spec error(String.t(), String.t()) :: H.Tool.tool_output()
  def error(code, message) do
    %{
      content: [%{"type" => "text", "text" => message}],
      details: %{},
      is_error: true,
      diagnostic: code
    }
  end

  @impl true
  def name, do: "code"

  @impl true
  def description do
    "Run bounded JavaScript in WASM. Pure computation returns JSON. To compose tools, return h.plan(input.items.map(item => h.call(function_id, arguments, label)), {on_error: 'stop', reduce: 'return results;'}). h.call and namespace helpers create operation descriptors, NOT live tool calls; awaiting them does not execute effects. Plans execute sequentially through normal approvals/leases; reducer receives committed results. Discover contracts first. No filesystem/network/Node APIs inside JS. Interrupted source is not restarted."
  end

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "source" => %{"type" => "string", "minLength" => 1, "maxLength" => 32_768},
        "input" => %{"description" => "Explicit JSON input; no ambient session data."}
      },
      "required" => ["source"],
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: false

  @impl true
  def execute(args, context) do
    request = %{
      "version" => 1,
      "source" => args["source"],
      "input" => args["input"],
      "results" => Map.get(context, :code_mode_results, []),
      "capabilities" =>
        H.CodeMode.Catalogue.function_ids(%{
          capabilities: Map.get(context, :code_mode_capabilities, []),
          tools: Map.get(context, :code_mode_tools, %{})
        })
    }

    case H.CodeMode.Runtime.run(request, Map.get(context, :code_mode_runtime, [])) do
      {:ok, value} -> {:ok, output(value)}
      {:error, code, message} -> {:error, error(code, message)}
    end
  end
end
