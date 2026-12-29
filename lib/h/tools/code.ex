defmodule H.Tools.Code do
  @moduledoc """
  Isolated JavaScript with live asynchronous calls to authorized host tools.

  Only this outer invocation and minimal child cancellation ownership are recorded;
  there are no durable inner calls. An uncaught error fails the invocation
  without rolling back earlier effects. Interrupted scripts are never replayed.
  The sandbox has no ambient filesystem, network or Node APIs; host tools retain
  their ordinary authority, working-directory and approval boundaries.
  """
  @behaviour H.Tool

  @doc "Default coordinator timeout for a single Code Mode runner invocation."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: 125_000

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
    "Run isolated JavaScript with live async tools. Use await tools.fs.read(args), await tools.call(function_id, args), and await api(discovery_request). Calls return documented result envelopes; tool failures throw catchable errors. Use results to branch, loop and call more tools in the same script. Return a JSON value. No filesystem/network/Node APIs. Await every call; execution is bounded to 120 seconds, 32 concurrent host calls and 256 total calls. Live waits retain the runner; direct tools support longer parked waits. Earlier effects remain after failure; interrupted source is never restarted. Discover contracts first."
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
      "version" => 2,
      "source" => args["source"],
      "input" => args["input"],
      "capabilities" =>
        H.CodeMode.Catalogue.function_ids(%{
          capabilities: Map.get(context, :code_mode_capabilities, []),
          tools: Map.get(context, :code_mode_tools, %{})
        })
    }

    opts =
      context
      |> Map.get(:code_mode_runtime, [])
      |> Keyword.put(:call, Map.get(context, :code_mode_call))
      |> Keyword.put(:call_start, Map.get(context, :code_mode_call_start))

    case H.CodeMode.Runtime.run(request, opts) do
      {:ok, value} -> {:ok, output(value)}
      {:error, code, message} -> {:error, error(code, message)}
    end
  end
end
