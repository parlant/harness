defmodule H.CodeMode.PlanTest do
  use ExUnit.Case, async: true

  alias H.CodeMode.Plan

  @names ~w(read write edit bash search_history subagent wait_signal)

  test "canonical fixed sequential plans round-trip as plain JSON with literal arguments" do
    value =
      plan([
        op("fs.read", %{"path" => "${results[0].path}", "limit" => 3}),
        op("fs.write", %{"path" => "a", "content" => "{{results}}"}),
        op("fs.edit", %{"path" => "a", "edits" => [%{"old_text" => "a", "new_text" => "b"}]}),
        op("exec.bash", %{"command" => "echo no-execution"}),
        op("history.search", %{"query" => "earlier", "limit" => 2}),
        op("agents.wait", %{"prompt" => "Review the supplied text", "read_only" => true}),
        Map.put(
          op("signals.wait", %{"topic" => "review:done", "timeout_ms" => 100}),
          "label",
          "Finish"
        )
      ])
      |> Map.put("reduce", "return input.results.map(x => x);")

    assert {:ok, canonical} = Plan.validate(value, @names)
    assert get_in(canonical, ["operations", Access.at(5), "arguments", "mode"]) == "wait"

    assert get_in(canonical, ["operations", Access.at(0), "arguments", "path"]) ==
             "${results[0].path}"

    assert get_in(canonical, ["operations", Access.at(6), "label"]) == "Finish"
    assert {:ok, ^canonical} = Plan.validate(canonical, @names)
    assert JSON.decode!(JSON.encode!(canonical)) == canonical
    refute JSON.encode!(canonical) =~ "Elixir."
    refute Map.has_key?(hd(canonical["operations"]), "args")
    refute Map.has_key?(hd(canonical["operations"]), "module")
  end

  test "result recognition is a discriminator, not validation" do
    assert Plan.result?(%{"type" => "h.code.plan"})
    assert Plan.result?(%{"type" => "h.code.plan", "operations" => self()})
    refute Plan.result?(%{type: "h.code.plan"})
    refute Plan.result?(%{"type" => "h.code.plan.v1"})
    refute Plan.result?(%{"__struct__" => "x", "type" => "h.code.result"})
    refute Plan.result?(%{"type" => "h.code.plan", __struct__: SomeStruct})
    for value <- [nil, [], "h.code.plan", 1, self()], do: refute(Plan.result?(value))
  end

  test "envelope, operation fields, version and on_error are strict" do
    valid = plan([op("fs.read", %{"path" => "a"})])
    assert {:ok, _} = Plan.validate(Map.put(valid, "on_error", "continue"), @names)
    assert {:ok, _} = Plan.validate(plan([]), [])

    for value <- [
          nil,
          [],
          %{},
          Map.put(valid, "version", 1.0),
          Map.put(valid, "version", 2),
          Map.put(valid, "type", "plan"),
          Map.put(valid, "on_error", "retry"),
          Map.delete(valid, "on_error"),
          Map.delete(valid, "operations"),
          Map.put(valid, "operations", %{}),
          Map.put(valid, "parallel", true),
          Map.put(valid, "reduce", nil),
          Map.put(valid, "reduce", %{"source" => "return 1"})
        ] do
      assert {:error, _} = Plan.validate(value, @names)
    end

    for operation <- [
          %{},
          %{"function" => "fs.read", "args" => %{"path" => "a"}},
          op("fs.read", []),
          Map.put(op("fs.read", %{"path" => "a"}), "label", nil),
          Map.put(op("fs.read", %{"path" => "a"}), "depends_on", [0]),
          Map.put(op("fs.read", %{"path" => "a"}), "tool", "read"),
          %{"function" => "fs.read", "arguments" => %{"path" => %{"$ref" => "0.path"}}}
        ] do
      assert {:error, _} = Plan.validate(plan([operation]), @names)
    end
  end

  test "capability denial and function IDs never resolve from modules, tools or aliases" do
    for allowed <- [
          nil,
          [],
          ["code", "discover"],
          ["fs.read"],
          [:read],
          ["read", :bash],
          ["read" | :tail]
        ] do
      assert {:error, "function unavailable"} =
               Plan.validate(plan([op("fs.read", %{"path" => "a"})]), allowed)
    end

    for id <- ["read", "h.fs.read", "fs.read@1", "agents.start", "Elixir.H.Tools.Read", "unknown"] do
      assert {:error, "function unavailable"} = Plan.validate(plan([op(id, %{})]), @names)
    end
  end

  test "underlying schemas validate each tool and do not echo sensitive values" do
    for {id, args} <- [
          {"fs.read", %{"path" => "a", "limit" => 0}},
          {"fs.read", %{"path" => "a", "cwd" => "relative"}},
          {"fs.write", %{"path" => "a"}},
          {"fs.edit", %{"path" => "a", "edits" => []}},
          {"exec.bash", %{"command" => 42}},
          {"history.search", %{"query" => "a", "limit" => 101}},
          {"signals.wait", %{"topic" => "wrong topic"}},
          {"signals.wait", %{"topic" => "ok", "timeout_ms" => 99}},
          {"signals.wait", %{"topic" => "ok", "timeout_ms" => 86_400_001}},
          {"fs.read", %{"path" => "a", "extra" => "secret-do-not-echo"}},
          {"fs.read", %{"path" => "a", "limit" => "secret-do-not-echo"}}
        ] do
      assert {:error, "invalid function arguments"} = Plan.validate(plan([op(id, args)]), @names)
    end
  end

  test "agents.wait is pinned and requires a prompt; signal schema is unchanged" do
    for mode <- ["start", "await", "steer", "abort", nil, 1] do
      assert {:error, _} =
               Plan.validate(
                 plan([op("agents.wait", %{"mode" => mode, "prompt" => "work"})]),
                 @names
               )
    end

    for args <- [%{}, %{"prompt" => ""}, %{"prompt" => 3}] do
      assert {:error, _} = Plan.validate(plan([op("agents.wait", args)]), @names)
    end

    assert {:ok, _} =
             Plan.validate(
               plan([op("agents.wait", %{"prompt" => "work", "mode" => "wait"})]),
               @names
             )

    assert {:ok, _} =
             Plan.validate(
               plan([op("signals.wait", %{"topic" => "x", "timeout_ms" => 86_400_000})]),
               @names
             )
  end

  test "agents.wait creates only read-only new children and preserves explicit spawn options" do
    args = %{
      "prompt" => "Review supplied code",
      "model" => "fake:coder",
      "thinking" => "high",
      "title" => "Review",
      "cwd" => "/explicit/host/authority"
    }

    assert {:ok, %{"operations" => [%{"arguments" => canonical}]}} =
             Plan.validate(plan([op("agents.wait", args)]), @names)

    assert canonical == Map.merge(args, %{"mode" => "wait", "read_only" => true})

    for {key, value} <- [
          {"read_only", false},
          {"read_only", nil},
          {"read_only", "true"},
          {"session_id", "existing-child"},
          {"session_id", nil},
          {"request_id", "existing-request"},
          {"request_id", nil}
        ] do
      assert {:error, _} =
               Plan.validate(plan([op("agents.wait", Map.put(args, key, value))]), @names)
    end
  end

  test "operation, reducer and label byte boundaries" do
    operation = op("fs.read", %{"path" => "a"})
    assert {:ok, _} = Plan.validate(plan(List.duplicate(operation, 64)), @names)
    assert {:error, _} = Plan.validate(plan(List.duplicate(operation, 65)), @names)

    for {field, limit} <- [{"reduce", 32_768}, {"label", 160}] do
      at_limit = String.duplicate("é", div(limit, 2))

      value =
        if field == "reduce",
          do: Map.put(plan([]), field, at_limit),
          else: plan([Map.put(operation, field, at_limit)])

      assert {:ok, _} = Plan.validate(value, @names)

      oversized =
        if field == "reduce",
          do: Map.put(value, field, at_limit <> "a"),
          else: put_in(value, ["operations", Access.at(0), field], at_limit <> "a")

      assert {:error, _} = Plan.validate(oversized, @names)
    end
  end

  test "aggregate compact JSON size counts escaping and checks canonical base args" do
    value = plan([op("fs.write", %{"path" => "a", "content" => ""})])
    overhead = byte_size(JSON.encode!(value))

    value =
      put_in(
        value,
        ["operations", Access.at(0), "arguments", "content"],
        String.duplicate("x", 262_144 - overhead)
      )

    assert byte_size(JSON.encode!(value)) == 262_144
    assert {:ok, _} = Plan.validate(value, @names)

    assert {:error, _} =
             Plan.validate(
               update_in(
                 value,
                 ["operations", Access.at(0), "arguments", "content"],
                 &(&1 <> "x")
               ),
               @names
             )

    escaped =
      plan([op("fs.write", %{"path" => "a", "content" => String.duplicate(<<0>>, 50_000)})])

    assert {:error, _} = Plan.validate(escaped, @names)

    value = plan([op("agents.wait", %{"prompt" => ""})])
    overhead = byte_size(JSON.encode!(value))

    value =
      put_in(
        value,
        ["operations", Access.at(0), "arguments", "prompt"],
        String.duplicate("x", 262_144 - overhead)
      )

    assert {:error, _} = Plan.validate(value, @names)
  end

  test "explicit JSON recursion rejects runtime values, structs, invalid strings and oversized trees" do
    invalid = [
      self(),
      make_ref(),
      fn -> :secret end,
      {:secret, "do-not-echo"},
      :secret,
      %{secret: "do-not-echo"},
      %URI{path: "do-not-echo"},
      <<255>>,
      <<1::1>>,
      ["x" | :bad_tail],
      9_007_199_254_740_992,
      -9_007_199_254_740_992,
      %{<<255>> => "value"},
      %{1 => "value"},
      Enum.reduce(1..34, nil, fn _, acc -> [acc] end),
      List.duplicate(nil, 32_769)
    ]

    for term <- invalid do
      assert {:error, "plan must be bounded plain JSON"} =
               Plan.validate(plan([op("fs.write", %{"path" => "a", "content" => term})]), @names)
    end

    assert {:error, "invalid function arguments"} =
             Plan.validate(plan([op("fs.read", %{"path" => 1.5})]), @names)

    assert {:error, "invalid function arguments"} =
             Plan.validate(plan([op("fs.read", %{"path" => 9_007_199_254_740_991})]), @names)

    assert {:error, "plan must be bounded plain JSON"} =
             Plan.validate(%{type: "h.code.plan"}, @names)
  end

  test "unknown inputs do not create atoms" do
    # Check the specific names, not a global atom count racing other async tests.
    prefix = "untrusted-code-mode-function-#{System.unique_integer([:positive])}"

    for n <- 1..100 do
      name = "#{prefix}-#{n}"
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      assert {:error, _} = Plan.validate(plan([op(name, %{})]), @names)
      assert {:error, _} = Plan.validate(Map.put(plan([]), name, nil), @names)
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  defp plan(operations),
    do: %{
      "type" => "h.code.plan",
      "version" => 1,
      "operations" => operations,
      "on_error" => "stop"
    }

  defp op(function, arguments), do: %{"function" => function, "arguments" => arguments}
end
