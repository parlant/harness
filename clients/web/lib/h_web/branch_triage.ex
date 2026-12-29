defmodule HWeb.BranchTriage do
  @moduledoc "Extracts branch control fields from LiveView events without trusting event IDs."

  def params(params) do
    Enum.reduce(~w(title archived needs_attention), %{}, fn field, attrs ->
      case Map.fetch(params, field) do
        {:ok, value} when field in ~w(archived needs_attention) ->
          Map.put(attrs, field, value == "true")

        {:ok, value} ->
          Map.put(attrs, field, value)

        :error ->
          attrs
      end
    end)
  end
end
