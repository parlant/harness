defmodule H.CodeMode.Plan do
  @moduledoc """
  Validates authorized sequential calls returned by a pure Code Mode evaluator.

  Canonical plans retain string keys and `function`, `arguments`, and optional
  `label` on each operation. Fixed base arguments (subagent wait mode and
  read_only true for new children only) are materialized, but modules and runtime
  handles never enter the plan. Existing-child controls are rejected.
  Dispatch must resolve again against current capabilities and apply normal
  admission, approval, lease and recovery rules. Validation executes nothing.

  Limits: 64 operations, 32768 UTF-8 bytes of reducer source, 160 UTF-8 bytes per
  label, and 262144 bytes of compact JSON (including escaping). JSON is checked
  recursively before schema validation: at most 32 nesting levels and 32768
  values, string keys only, no structs or runtime terms, and integers within
  JavaScript's safe integer range. References, templates, dependencies and
  parallel calls have no special interpretation; argument strings are literal.
  Reducer source is bounded text, not parsed or executed by this module.
  """

  alias H.CodeMode.Catalogue

  @max_json_bytes 262_144
  @max_nodes 32_768
  @plan_fields ~w(type version operations on_error reduce)
  @operation_fields ~w(function arguments label)
  @plan_specs [
    {:type, {:literal, "h.code.plan"}, required: true},
    {:version, {:literal, 1}, required: true},
    {:operations, {:list, :map, max_length: 64}, required: true},
    {:on_error, {:enum, ["stop", "continue"]}, required: true},
    {:reduce, :string}
  ]

  @doc "Recognizes only the exact string type discriminator; does not validate."
  @spec result?(term()) :: boolean()
  def result?(%{"type" => "h.code.plan"} = value) when not is_struct(value), do: true
  def result?(_), do: false

  @doc "Returns a bounded canonical JSON plan or a value-free validation error."
  @spec validate(term(), term()) :: {:ok, map()} | {:error, String.t()}
  def validate(value, allowed_names) do
    with :ok <- bounded_json(value),
         :ok <- fields(value, @plan_fields),
         {:ok, plan} <- H.Schema.validate_map(value, @plan_specs),
         :ok <- version(plan.version),
         :ok <- optional_text(value, "reduce", 32_768),
         {:ok, operations} <- operations(plan.operations, allowed_names),
         canonical = Map.put(value, "operations", operations),
         :ok <- bounded_json(canonical) do
      {:ok, canonical}
    end
  end

  defp version(1), do: :ok
  defp version(_), do: {:error, "unsupported plan version"}

  defp operations(operations, allowed_names) do
    operations
    |> Enum.reduce_while({:ok, []}, fn operation, {:ok, acc} ->
      case operation(operation, allowed_names) do
        {:ok, canonical} -> {:cont, {:ok, [canonical | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp operation(value, allowed_names) do
    with :ok <- fields(value, @operation_fields),
         {:ok, operation} <-
           H.Schema.validate_map(value, [
             {:function, :string, required: true},
             {:arguments, :map, required: true},
             {:label, :string}
           ]),
         :ok <- optional_text(value, "label", 160),
         {:ok, module, base_args} <- Catalogue.resolve(operation.function, allowed_names),
         :ok <- fixed_arguments(operation.arguments, base_args),
         arguments = Map.merge(operation.arguments, base_args),
         :ok <- wait_arguments(operation.function, arguments),
         {:ok, validated} <- tool_arguments(module, arguments) do
      {:ok, Map.put(value, "arguments", validated)}
    end
  end

  defp fixed_arguments(arguments, base_args) do
    if Enum.all?(base_args, fn {key, value} -> Map.get(arguments, key, value) === value end),
      do: :ok,
      else: {:error, "arguments conflict with fixed function arguments"}
  end

  defp wait_arguments("agents.wait", arguments)
       when is_map_key(arguments, "session_id") or is_map_key(arguments, "request_id"),
       do: {:error, "agents.wait supports new read-only children only"}

  defp wait_arguments("agents.wait", %{"prompt" => prompt})
       when is_binary(prompt) and byte_size(prompt) > 0,
       do: :ok

  defp wait_arguments("agents.wait", _), do: {:error, "agents.wait requires a non-empty prompt"}
  defp wait_arguments(_, _), do: :ok

  defp tool_arguments(module, arguments) do
    case H.Tool.validate_args(module, arguments) do
      {:ok, validated} -> {:ok, validated}
      # JSV errors can include submitted values. Never expose them here.
      {:error, _} -> {:error, "invalid function arguments"}
    end
  end

  defp fields(value, allowed) when is_map(value) do
    if Enum.all?(Map.keys(value), &(&1 in allowed)),
      do: :ok,
      else: {:error, "unexpected fields"}
  end

  defp fields(_, _), do: {:error, "expected a JSON object"}

  defp optional_text(value, key, max_bytes) do
    case Map.fetch(value, key) do
      :error -> :ok
      {:ok, text} when is_binary(text) and byte_size(text) <= max_bytes -> :ok
      _ -> {:error, "#{key} must be a string of at most #{max_bytes} bytes"}
    end
  end

  defp bounded_json(value) do
    case json(value, 0, {@max_json_bytes, @max_nodes}) do
      {:ok, _budget} -> :ok
      {:error, _} -> {:error, "plan must be bounded plain JSON"}
    end
  end

  defp json(_, depth, _) when depth > 32, do: {:error, :depth}
  defp json(_, _, {bytes, nodes}) when bytes < 0 or nodes <= 0, do: {:error, :budget}

  defp json(value, _, budget) when is_binary(value), do: json_string(value, budget)
  defp json(nil, _, budget), do: consume(budget, 4, 1)
  defp json(true, _, budget), do: consume(budget, 4, 1)
  defp json(false, _, budget), do: consume(budget, 5, 1)

  defp json(value, _, budget)
       when is_integer(value) and value >= -9_007_199_254_740_991 and
              value <= 9_007_199_254_740_991,
       do: consume(budget, byte_size(Integer.to_string(value)), 1)

  # BEAM floats are finite IEEE doubles; NaN/infinity cannot be constructed as floats.
  defp json(value, _, budget) when is_float(value),
    do: consume(budget, byte_size(JSON.encode!(value)), 1)

  defp json(value, depth, budget) when is_map(value) and not is_struct(value) do
    with {:ok, budget} <- consume(budget, 2, 1) do
      value
      |> Enum.reduce_while({:ok, budget, 0}, fn {key, value}, {:ok, budget, separator} ->
        with {:ok, budget} <- consume(budget, separator + 1, 0),
             {:ok, budget} <- json_key(key, budget),
             {:ok, budget} <- json(value, depth + 1, budget) do
          {:cont, {:ok, budget, 1}}
        else
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, budget, _} -> {:ok, budget}
        error -> error
      end
    end
  end

  defp json(value, depth, budget) when is_list(value) do
    with {:ok, budget} <- consume(budget, 2, 1) do
      json_list(value, depth + 1, budget, 0)
    end
  end

  defp json(_, _, _), do: {:error, :not_json}

  defp json_list([], _, budget, _), do: {:ok, budget}

  defp json_list([head | tail], depth, budget, separator) do
    with {:ok, budget} <- consume(budget, separator, 0),
         {:ok, budget} <- json(head, depth, budget) do
      json_list(tail, depth, budget, 1)
    end
  end

  defp json_list(_, _, _, _), do: {:error, :not_json}

  defp json_key(key, budget) when is_binary(key), do: json_string(key, budget)
  defp json_key(_, _), do: {:error, :not_json}

  defp json_string(value, {bytes, _} = budget) when byte_size(value) <= bytes do
    if String.valid?(value),
      do: consume(budget, byte_size(JSON.encode!(value)), 1),
      else: {:error, :not_json}
  end

  defp json_string(_, _), do: {:error, :budget}

  defp consume({bytes, nodes}, used_bytes, used_nodes)
       when bytes >= used_bytes and nodes >= used_nodes,
       do: {:ok, {bytes - used_bytes, nodes - used_nodes}}

  defp consume(_, _, _), do: {:error, :budget}
end
