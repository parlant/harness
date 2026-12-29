defmodule H.CodeMode.Binding do
  @moduledoc false

  alias H.CodeMode.Catalogue

  @legacy %{
    "fs.read" => H.Tools.Read,
    "fs.write" => H.Tools.Write,
    "fs.edit" => H.Tools.Edit,
    "exec.bash" => H.Tools.Bash,
    "history.search" => H.Tools.SearchHistory,
    "agents.wait" => H.Tools.Subagent,
    "signals.wait" => H.Tools.WaitSignal
  }

  @spec check(map(), map()) :: :ok | {:error, String.t(), String.t()}
  def check(%{checkpoint: cp}, scope) do
    with {:ok, snapshot} <- Catalogue.snapshot(scope),
         {:ok, module, _defaults} <- Catalogue.resolve(cp["function"], snapshot),
         :ok <- identity(module, cp),
         :ok <- contract(cp, snapshot) do
      :ok
    else
      _ ->
        {:error, "catalogue_version_unavailable",
         "Prepared function contract is unavailable or changed; submit a new plan."}
    end
  end

  @spec names(term()) :: [String.t()]
  def names(scope) do
    case Catalogue.snapshot(scope) do
      {:ok, snapshot} ->
        Enum.flat_map(Catalogue.function_ids(snapshot), fn id ->
          case Catalogue.resolve(id, snapshot) do
            {:ok, module, _} -> [module.name()]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp identity(module, cp) do
    if module.name() == cp["name"] and Atom.to_string(module.replay()) == cp["replay"],
      do: :ok,
      else: :error
  end

  defp contract(%{"code_contract" => expected, "function" => id}, scope)
       when is_binary(expected) do
    case Catalogue.fingerprint(id, scope) do
      {:ok, ^expected} -> :ok
      _ -> :error
    end
  end

  # Compatibility is deliberately restricted to the original seven fixed
  # adapters. Missing pins never authorize new extension operations.
  defp contract(%{"function" => id} = cp, scope) do
    case Catalogue.resolve(id, scope) do
      {:ok, module, _} ->
        if not Map.has_key?(cp, "code_contract") and Map.get(@legacy, id) == module,
          do: :ok,
          else: :error

      _ ->
        :error
    end
  end

  defp contract(_, _), do: :error
end
