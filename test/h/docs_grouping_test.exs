defmodule H.DocsGroupingTest do
  use ExUnit.Case, async: true

  describe "mix.exs groups_for_modules" do
    test "lists every public :harness module in lib/ exactly once with no stale or hidden entries" do
      Application.load(:harness)
      {:ok, all_modules} = :application.get_key(:harness, :modules)
      lib_prefix = Path.expand("lib") <> "/"
      app_modules = Enum.filter(all_modules, &lib_module?(&1, lib_prefix))

      grouped_list =
        H.MixProject.project()
        |> Keyword.fetch!(:docs)
        |> Keyword.fetch!(:groups_for_modules)
        |> Enum.flat_map(fn {_group, mods} -> mods end)

      assert grouped_list == Enum.uniq(grouped_list),
             "Duplicate modules in mix.exs groups_for_modules: #{inspect(grouped_list -- Enum.uniq(grouped_list))}"

      grouped_set = MapSet.new(grouped_list)
      app_set = MapSet.new(app_modules)

      public_modules =
        app_modules
        |> Enum.filter(&public_module?/1)
        |> Enum.sort()

      ungrouped = Enum.reject(public_modules, &MapSet.member?(grouped_set, &1))

      assert ungrouped == [],
             "Public :harness modules missing from mix.exs groups_for_modules (add them or declare @moduledoc false): #{inspect(ungrouped)}"

      stale = Enum.reject(grouped_list, &MapSet.member?(app_set, &1))

      assert stale == [],
             "Non-existent modules listed in mix.exs groups_for_modules: #{inspect(stale)}"

      hidden_grouped =
        grouped_list
        |> Enum.filter(&MapSet.member?(app_set, &1))
        |> Enum.reject(&public_module?/1)

      assert hidden_grouped == [],
             "@moduledoc false modules listed in mix.exs groups_for_modules: #{inspect(hidden_grouped)}"
    end
  end

  defp lib_module?(mod, lib_prefix) do
    case mod.module_info(:compile)[:source] do
      source when is_list(source) ->
        source |> List.to_string() |> String.starts_with?(lib_prefix)

      _ ->
        false
    end
  end

  defp public_module?(mod) do
    case Code.fetch_docs(mod) do
      {:docs_v1, _, _, _, :hidden, _, _} -> false
      {:docs_v1, _, _, _, _, _, _} -> true
      _ -> false
    end
  end
end
