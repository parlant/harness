defmodule Extensions.EditorHost.CodeModeTest do
  use ExUnit.Case, async: true

  alias Extensions.EditorHost.{Broker, BufferSummaryTool, CodeModeHarness, Harness}
  alias H.CodeMode.{Catalogue, Plan}
  alias H.ExecutionEnv
  alias H.Harness.{CodeMode, Coding}

  setup do
    root =
      Path.join(System.tmp_dir!(), "h-editor-code-mode-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{env: ExecutionEnv.Host.new(root), cwd: root}
  end

  describe "BufferSummaryTool.code_mode/0" do
    test "advertises only trusted static metadata, retaining the existing tool contract" do
      assert BufferSummaryTool.code_mode() == %{
               id: "editor.buffer_summary",
               summary:
                 "Read a bounded live editor buffer summary for the session workspace at an expected revision.",
               version: 1,
               aliases: [],
               tags: []
             }

      assert BufferSummaryTool.name() == "editor_buffer_summary"
      assert BufferSummaryTool.replay() == :safe
      refute BufferSummaryTool.mutating?()
      assert BufferSummaryTool.parameters_schema()["required"] == ["path", "expected_revision"]
    end
  end

  describe "CodeModeHarness.tools/1" do
    test "adds an opt-in profile without changing editor_coding" do
      assert CodeModeHarness.id() == "editor_code_mode"
      assert CodeModeHarness.descriptor().id == CodeModeHarness.id()
      assert CodeModeHarness.tools() == CodeMode.tools() ++ [BufferSummaryTool]

      assert CodeModeHarness.tools(session_depth: 1) ==
               CodeMode.tools(session_depth: 1) ++ [BufferSummaryTool]

      assert Harness.id() == "editor_coding"
      assert Harness.tools() == Coding.tools() ++ [BufferSummaryTool]
      refute H.Tools.Code in Harness.tools()
      refute H.Tools.Discover in Harness.tools()

      assert CodeModeHarness.tools(tools: []) == []
      assert CodeModeHarness.tools(tools: [H.Tools.Read]) == [H.Tools.Read]
    end
  end

  describe "CodeModeHarness.bootstrap_agent/3" do
    test "selects the profile tools by default and preserves explicit overrides", %{env: env} do
      assert {:ok, agent} =
               CodeModeHarness.bootstrap_agent(env, %{"instructions" => "test instructions"})

      assert agent["tools"] == Enum.map(CodeModeHarness.tools(), & &1.name())
      assert agent["instructions"] == "test instructions"

      for overrides <- [
            %{"tools" => []},
            %{tools: []},
            %{"tools" => ["editor_buffer_summary"]},
            %{tools: ["read"]}
          ] do
        overrides = Map.put(overrides, "instructions", "test instructions")
        assert {:ok, ^overrides} = CodeModeHarness.bootstrap_agent(env, overrides)
      end

      assert {:ok, %{"tools" => ["read"]}} =
               CodeModeHarness.bootstrap_agent(env, %{"instructions" => "test"},
                 tools: [H.Tools.Read]
               )

      assert {:ok, %{"tools" => []}} =
               CodeModeHarness.bootstrap_agent(env, %{"instructions" => "test"}, tools: [])
    end
  end

  describe "CodeModeHarness.prepare_context/2" do
    test "retains Code Mode preparation guidance" do
      assert CodeModeHarness.prepare_context(%{}, []) == CodeMode.prepare_context(%{}, [])
    end
  end

  describe "installed catalogue and live execution" do
    test "discovers, validates, then executes against an owner-paired fake host", ctx do
      broker = start_supervised!({Broker, name: nil})
      scope = scope()
      args = %{"path" => "main.ex", "expected_revision" => "rev-1", "max_lines" => 20}
      context = %{env: ctx.env, broker: broker, session_id: "test", conversation_id: 1}

      assert {:ok, %{"results" => [%{"id" => "editor.buffer_summary"}]}} =
               Catalogue.search("editor.buffer_summary", scope)

      assert {:ok, %{"definitions" => [definition]} = description} =
               Catalogue.describe(["editor.buffer_summary"], scope)

      assert {:ok, fingerprint} = Catalogue.fingerprint("editor.buffer_summary", scope)
      assert is_binary(fingerprint)

      assert definition["input_schema"] == BufferSummaryTool.parameters_schema()
      assert definition["capabilities"] == [BufferSummaryTool.name()]
      assert definition["replay_policy"] == "safe"
      assert definition["mutating"] == false
      assert JSON.decode!(JSON.encode!(definition)) == definition

      # An installed, selected contract is discoverable even with no live host.
      assert {:ok, validated} = Plan.validate(plan(args), scope)
      assert {:ok, BufferSummaryTool, %{}} = Catalogue.resolve("editor.buffer_summary", scope)

      assert {:error, %{diagnostic: "tool_unavailable"}} =
               BufferSummaryTool.execute(args, context)

      parent = self()

      host =
        start_supervised!(%{
          id: :fake_editor,
          start: {Task, :start_link, [fn -> reply_once(broker, parent) end]},
          restart: :temporary
        })

      assert {:ok, grant} = Broker.issue_grant(ctx.cwd, server: broker)

      assert {:ok, %{host_generation: 1}} =
               Broker.claim_grant(
                 grant.grant_token,
                 host,
                 %{cwd: ctx.cwd, capabilities: [BufferSummaryTool.name()]},
                 server: broker
               )

      # Validation and discovery do not invoke the host or broaden grants.
      assert {:error, _} = Plan.validate(plan(Map.delete(args, "expected_revision")), scope)
      denied = %{scope | capabilities: []}
      assert {:error, "function unavailable"} = Plan.validate(plan(args), denied)
      assert {:error, "function unavailable"} = Catalogue.resolve("editor.buffer_summary", denied)

      assert {:error, "function unavailable"} =
               Catalogue.describe(["editor.buffer_summary"], denied)

      assert {:ok, %{"results" => []}} = Catalogue.search("editor.buffer_summary", denied)

      assert {:error, "function unavailable"} =
               Catalogue.resolve("editor.buffer_summary", %{scope | tools: %{}})

      refute_received {:host_invoked, _}

      [operation] = validated["operations"]
      assert {:ok, tool, base} = Catalogue.resolve(operation["function"], scope)
      assert {:ok, result} = tool.execute(Map.merge(operation["arguments"], base), context)
      assert result.content == [%{"type" => "text", "text" => "unsaved buffer summary"}]
      assert result.details["host_generation"] == 1
      refute result.is_error
      assert_receive {:host_invoked, payload}
      assert payload["args"] == args
      refute_received {:host_invoked, _}

      # Host availability does not alter the installed contract.
      assert :ok = Broker.disconnect_host(ctx.cwd, server: broker)

      assert {:error, %{diagnostic: "tool_unavailable"}} =
               tool.execute(operation["arguments"], context)

      assert Catalogue.describe(["editor.buffer_summary"], scope) == {:ok, description}
      assert Catalogue.fingerprint("editor.buffer_summary", scope) == {:ok, fingerprint}
    end
  end

  defp scope do
    %{
      capabilities: [BufferSummaryTool.name()],
      tools: %{BufferSummaryTool.name() => BufferSummaryTool}
    }
  end

  defp plan(args) do
    %{
      "type" => "h.code.plan",
      "version" => 1,
      "operations" => [%{"function" => "editor.buffer_summary", "arguments" => args}],
      "on_error" => "stop"
    }
  end

  defp reply_once(broker, parent) do
    receive do
      {:editor_host_invoke, payload} ->
        send(parent, {:host_invoked, payload})

        :ok =
          Broker.complete_invocation(
            payload["invocation_id"],
            payload["host_generation"],
            %{
              "invocation_id" => payload["invocation_id"],
              "host_generation" => payload["host_generation"],
              "status" => "ok",
              "revision" => payload["args"]["expected_revision"],
              "summary" => "unsaved buffer summary"
            },
            server: broker
          )
    end
  end
end
