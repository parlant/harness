defmodule H.CodeMode.Binding do
  @moduledoc false

  alias H.CodeMode.Catalogue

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
        |> Enum.uniq()

      _ ->
        []
    end
  end
end
