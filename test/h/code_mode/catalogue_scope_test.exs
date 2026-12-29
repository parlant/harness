defmodule H.CodeMode.CatalogueScopeTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Catalogue
  alias H.Test.CodeMode.Catalogue, as: Fixtures

  test "scope is host-only, authoritative, and requires explicit opt-in and grants" do
    scope = scope(Fixtures.Extension)
    assert {:ok, Fixtures.Extension, %{}} = Catalogue.resolve("editor.buffer_summary", scope)

    assert {:ok, %{"definitions" => [definition]}} =
             Catalogue.describe(["editor.buffer_summary"], scope)

    assert definition["version"] == 1
    assert definition["input_schema"] == Fixtures.Extension.parameters_schema()
    assert definition["capabilities"] == ["extension"]
    assert JSON.decode!(JSON.encode!(definition)) == definition
    refute JSON.encode!(definition) =~ "Elixir."

    for denied <- [
          %{scope | capabilities: []},
          %{scope | tools: %{}},
          %{capabilities: ["extension"], tools: %{"extension" => Fixtures.NotOptedIn}},
          %{"capabilities" => ["extension"], "tools" => %{"extension" => Fixtures.Extension}},
          %{capabilities: ["read"], tools: %{"read" => Fixtures.Impersonator}},
          %{capabilities: ["read"], tools: %{}},
          %{capabilities: ["read"], tools: %{"wrong_name" => H.Tools.Read}}
        ] do
      assert {:error, "function unavailable"} = Catalogue.resolve("fs.read", denied)
      assert {:error, "function unavailable"} = Catalogue.resolve("editor.buffer_summary", denied)
    end

    assert {:ok, H.Tools.Read, %{}} =
             Catalogue.resolve("fs.read", %{
               capabilities: ["read"],
               tools: %{"read" => H.Tools.Read}
             })
  end

  test "metadata, schema bounds, recursion and builtin collisions fail closed" do
    for module <- [
          Fixtures.Invalid,
          Fixtures.Extra,
          Fixtures.BadSchema,
          Fixtures.RemoteSchema,
          Fixtures.Huge,
          Fixtures.Deep,
          Fixtures.StringKeys,
          Fixtures.Collision,
          Fixtures.Recursive
        ] do
      scope = scope(module)
      assert {:error, "catalogue metadata invalid"} = Catalogue.overview(scope)
      assert Catalogue.function_ids(scope) == []
      assert {:error, _} = Catalogue.resolve("editor.buffer_summary", scope)
    end

    for name <- ["code", "discover"] do
      assert {:ok, %{"results" => []}} =
               Catalogue.overview(%{capabilities: [name], tools: %{name => Fixtures.Extension}})
    end
  end

  test "duplicate IDs fail closed deterministically, never overriding another tool" do
    scope = %{
      capabilities: ["extension", "duplicate", "read"],
      tools: %{
        "extension" => Fixtures.Extension,
        "duplicate" => Fixtures.Duplicate,
        "read" => H.Tools.Read
      }
    }

    assert {:error, "duplicate catalogue IDs"} = Catalogue.overview(scope)

    assert Catalogue.overview(scope) ==
             Catalogue.overview(%{scope | capabilities: Enum.reverse(scope.capabilities)})

    assert {:error, _} = Catalogue.resolve("fs.read", scope)
  end

  test "denied invalid metadata is not inspected and does not change public revision" do
    assert Catalogue.overview(["read"]) ==
             Catalogue.overview(%{
               capabilities: ["read"],
               tools: %{"read" => H.Tools.Read, "invalid" => Fixtures.Invalid}
             })
  end

  test "fingerprint fences binding, version, and contract but not unrelated grants" do
    first = scope(Fixtures.Extension)
    assert {:ok, fingerprint} = Catalogue.fingerprint("editor.buffer_summary", first)
    assert byte_size(fingerprint) == 64

    expanded = %{
      first
      | capabilities: ["extension", "read"],
        tools: Map.put(first.tools, "read", H.Tools.Read)
    }

    assert {:ok, ^fingerprint} = Catalogue.fingerprint("editor.buffer_summary", expanded)

    assert {:ok, replacement} =
             Catalogue.fingerprint("editor.buffer_summary", scope(Fixtures.Replacement))

    refute fingerprint == replacement

    assert {:ok, version} =
             Catalogue.fingerprint("editor.buffer_summary", scope(Fixtures.VersionTwo))

    refute fingerprint == version
    assert {:error, "function unavailable"} = Catalogue.fingerprint("editor.buffer_summary", [])

    # Public revisions deliberately contain no module identity.
    assert Catalogue.overview(first) == Catalogue.overview(scope(Fixtures.Replacement))
    refute Catalogue.overview(first) == Catalogue.overview(expanded)
  end

  test "parameter names and documentation are searchable and namespace ranking is scoped" do
    scope = scope(Fixtures.Extension)

    for query <- ["selection_range", "highlighted region", "unsaved buffers"] do
      assert {:ok, %{"results" => [%{"id" => "editor.buffer_summary"}]}} =
               Catalogue.search(query, scope)
    end

    assert {:ok, %{"results" => []}} = Catalogue.search("buffers", scope, namespace: "fs")

    assert {:ok, %{"results" => [%{"id" => "editor.buffer_summary"}]}} =
             Catalogue.namespace("editor", scope)

    assert Catalogue.namespace("unknown", scope) == Catalogue.namespace("fs", scope)
    assert {:error, _} = Catalogue.namespace("editor.*", scope)
  end

  defp scope(module), do: %{capabilities: [module.name()], tools: %{module.name() => module}}
end
