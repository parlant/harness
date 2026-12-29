defmodule H.CodeMode.BindingTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.{Binding, Catalogue, Plan}

  defp scope(names, tools), do: %{capabilities: names, tools: Map.new(tools, &{&1.name(), &1})}

  defp task(id, scope) do
    {:ok, mod, _} = Catalogue.resolve(id, scope)
    {:ok, fingerprint} = Catalogue.fingerprint(id, scope)

    %{
      checkpoint: %{
        "function" => id,
        "name" => mod.name(),
        "replay" => Atom.to_string(mod.replay()),
        "code_contract" => fingerprint
      }
    }
  end

  test "contract pins fence revocation, tampering and missing adapters" do
    scope = scope(["discovery_probe"], [H.Test.DiscoveryTool])
    task = task("probe.read", scope)
    assert :ok = Binding.check(task, scope)

    for denied <- [%{scope | capabilities: []}, %{scope | tools: %{}}] do
      assert {:error, "catalogue_version_unavailable", _} = Binding.check(task, denied)
    end

    for {field, value} <- [
          {"code_contract", "old-version"},
          {"code_contract", nil},
          {"name", "other_tool"},
          {"replay", "unsafe"}
        ] do
      changed = put_in(task.checkpoint[field], value)
      assert {:error, "catalogue_version_unavailable", _} = Binding.check(changed, scope)
    end

    unpinned = update_in(task.checkpoint, &Map.delete(&1, "code_contract"))
    assert {:error, "catalogue_version_unavailable", _} = Binding.check(unpinned, scope)
  end

  test "unrelated grants do not invalidate a prepared function" do
    scope = scope(["discovery_probe", "read"], [H.Test.DiscoveryTool, H.Tools.Read])
    task = task("probe.read", scope)
    assert :ok = Binding.check(task, %{scope | capabilities: ["discovery_probe"]})
  end

  test "legacy unpinned operations only bind original builtin modules" do
    scope = scope(["read"], [H.Tools.Read])
    task = task("fs.read", scope) |> update_in([:checkpoint], &Map.delete(&1, "code_contract"))
    assert :ok = Binding.check(task, scope)
    replaced = %{scope | tools: %{"read" => H.Test.DiscoveryTool}}
    assert {:error, "catalogue_version_unavailable", _} = Binding.check(task, replaced)
  end

  test "deferred exposure retains partial adapters and absent entry-point fallbacks" do
    tools = [
      H.Tools.Code,
      H.Tools.Discover,
      H.Tools.Read,
      H.Tools.SearchHistory,
      H.Tools.Subagent
    ]

    names = Enum.map(tools, & &1.name())
    scope = scope(names, tools)
    specs = Enum.map(names, &%{name: &1})

    only =
      H.Session.CodeMode.offered_specs(specs, "code_mode",
        code_mode_scope: scope,
        code_mode_exposure: :only
      )

    assert Enum.map(only, & &1.name) == ["code", "discover", "subagent"]

    for excluded <- ["code", "discover"] do
      limited = %{scope | capabilities: names -- [excluded]}

      assert H.Session.CodeMode.offered_specs(specs, "code_mode", code_mode_scope: limited) ==
               specs
    end

    assert H.Session.CodeMode.offered_specs(specs, "coding", code_mode_scope: scope) == specs
  end

  test "extension plans validate actual tool arguments but never serialize the binding" do
    scope = scope(["discovery_probe"], [H.Test.DiscoveryTool])

    plan = %{
      "type" => "h.code.plan",
      "version" => 1,
      "on_error" => "stop",
      "operations" => [%{"function" => "probe.read", "arguments" => %{"value" => "x"}}]
    }

    assert {:ok, ^plan} = Plan.validate(plan, scope)
    refute JSON.encode!(plan) =~ "Elixir"
    invalid = put_in(plan, ["operations", Access.at(0), "arguments"], %{"value" => 1})
    assert {:error, "invalid function arguments"} = Plan.validate(invalid, scope)
  end
end
