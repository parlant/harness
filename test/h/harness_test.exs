defmodule H.HarnessTest do
  use ExUnit.Case, async: true

  alias H.Document
  alias H.ExecutionEnv
  alias H.ExecutionEnv.Host
  alias H.Harness
  alias H.Harness.Coding

  defmodule FakeAuditHarness do
    @behaviour H.Harness

    @impl true
    def id, do: "audit"

    @impl true
    def descriptor, do: %{id: "audit", name: "Audit", description: "Read-only audit harness"}

    @impl true
    def tools(_opts \\ []), do: [H.Tools.Read, H.Tools.SearchHistory]

    @impl true
    def bootstrap_agent(_env, overrides \\ %{}, _opts \\ []), do: {:ok, overrides}
  end

  defmodule VirtualExecutionEnv do
    @moduledoc false
    @behaviour H.ExecutionEnv

    def new(cwd, files) when is_binary(cwd) and is_map(files) do
      ExecutionEnv.new(__MODULE__, %{cwd: cwd, files: files})
    end

    @impl true
    def cwd(%{cwd: cwd}), do: cwd

    @impl true
    def resolve_path(%{cwd: cwd}, path) do
      {:ok, Path.expand(path, cwd)}
    end

    @impl true
    def read_file_lines(_state, _path, _opts), do: {:error, :enoent}

    @impl true
    def read_file_bytes(%{files: files} = state, path, opts) do
      {:ok, resolved} = resolve_path(state, path)
      max_bytes = Keyword.get(opts, :max_bytes, 65_536)

      case Map.fetch(files, resolved) do
        {:ok, content} when byte_size(content) > max_bytes -> {:error, :file_too_large}
        {:ok, content} -> {:ok, content}
        :error -> {:error, :enoent}
      end
    end

    @impl true
    def write_file(_state, _path, _content), do: {:error, :eacces}

    @impl true
    def list_dir(_state, _path, _opts), do: {:ok, %{entries: [], next_cursor: nil}}

    @impl true
    def exec(_state, _command, _opts), do: {:error, :unsupported}
  end

  setup do
    rand = :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "h-harness-test-#{System.unique_integer([:positive, :monotonic])}-#{rand}"
      )
      |> Path.expand()

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)
    {:ok, tmp_dir: tmp_dir}
  end

  describe "resolve/2" do
    test "resolves nil, \"coding\", and \"pi\" to H.Harness.Coding" do
      assert {:ok, Coding} = Harness.resolve(nil)
      assert {:ok, Coding} = Harness.resolve("coding")
      assert {:ok, Coding} = Harness.resolve("pi")
    end

    test "supports custom :harnesses map or module list and rejects unknown strings without creating atoms" do
      unknown = "unknown_harness_#{System.unique_integer([:positive])}"
      assert {:error, :unknown_harness} = Harness.resolve(unknown)

      assert_raise ArgumentError, fn ->
        String.to_existing_atom(unknown)
      end

      assert {:error, :unknown_harness} = Harness.resolve("")

      assert {:ok, FakeAuditHarness} =
               Harness.resolve("audit", harnesses: %{"audit" => FakeAuditHarness})

      assert {:ok, FakeAuditHarness} =
               Harness.resolve("audit", harnesses: [FakeAuditHarness])
    end
  end

  describe "H.Harness.Coding metadata and tools/1" do
    test "declares coding id, descriptor, and full coding toolset" do
      assert Coding.id() == "coding"
      assert %{id: "coding", name: "Coding", description: desc} = Coding.descriptor()
      assert desc != ""

      assert Coding.tools() == [
               H.Tools.Read,
               H.Tools.Write,
               H.Tools.Edit,
               H.Tools.Bash,
               H.Tools.SearchHistory,
               H.Tools.WaitSignal,
               H.Tools.Workspace,
               H.Tools.Subagent
             ]

      assert Coding.tools(session_depth: 1, max_subagent_depth: 1) == [
               H.Tools.Read,
               H.Tools.Write,
               H.Tools.Edit,
               H.Tools.Bash,
               H.Tools.SearchHistory,
               H.Tools.WaitSignal,
               H.Tools.Workspace
             ]
    end
  end

  describe "H.Harness.Coding.bootstrap_agent/3" do
    test "discovers AGENTS.md from stop_dir down to cwd outermost-to-innermost on disposable host dir",
         %{tmp_dir: tmp_dir} do
      above_stop = Path.join(tmp_dir, "above")
      workspace = Path.join(above_stop, "workspace")
      sub = Path.join(workspace, "apps/api")
      File.mkdir_p!(sub)

      File.write!(Path.join(above_stop, "AGENTS.md"), "# should NOT be included\n")
      File.write!(Path.join(workspace, "AGENTS.md"), "# Workspace rules\n")
      File.write!(Path.join(workspace, "apps/AGENTS.md"), "   \n\n")
      File.write!(Path.join(sub, "AGENTS.md"), "# API rules\n")

      env = Host.new(sub)

      assert {:ok, overrides} =
               Coding.bootstrap_agent(env, %{"model" => "fake:test"}, stop_dir: workspace)

      assert overrides["model"] == "fake:test"

      assert overrides["tools"] == [
               "read",
               "write",
               "edit",
               "bash",
               "search_history",
               "wait_signal",
               "workspace",
               "subagent"
             ]

      assert overrides["instructions"] == "# Workspace rules\n\n# API rules"

      {agent, _ops} = Document.configure_agent(Document.initial("agent"), overrides)
      assert agent["model"] == "fake:test"
      assert agent["instructions"] == "# Workspace rules\n\n# API rules"
    end

    test "discovers AGENTS.md exclusively through H.ExecutionEnv (works on non-host virtual env)" do
      env =
        VirtualExecutionEnv.new("/virtual/repo/packages/core", %{
          "/virtual/AGENTS.md" => "outermost",
          "/virtual/repo/AGENTS.md" => "repo rule",
          "/virtual/repo/packages/core/AGENTS.md" => "core rule"
        })

      assert {:ok, overrides} = Coding.bootstrap_agent(env, %{}, stop_dir: "/virtual/repo")
      assert overrides["instructions"] == "repo rule\n\ncore rule"
    end

    test "preserves explicit non-nil instructions and replaces nil instructions with discovered AGENTS.md",
         %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "AGENTS.md"), "discovered rule\n")
      env = Host.new(tmp_dir)

      assert {:ok, str_override} =
               Coding.bootstrap_agent(env, %{"instructions" => "explicit string"},
                 stop_dir: tmp_dir
               )

      assert str_override["instructions"] == "explicit string"

      assert {:ok, atom_override} =
               Coding.bootstrap_agent(env, %{instructions: "explicit atom"}, stop_dir: tmp_dir)

      assert atom_override[:instructions] == "explicit atom"
      refute Map.has_key?(atom_override, "instructions")

      assert {:ok, nil_override} =
               Coding.bootstrap_agent(env, %{instructions: nil}, stop_dir: tmp_dir)

      assert nil_override["instructions"] == "discovered rule"
      refute Map.has_key?(nil_override, :instructions)
    end

    test "skips AGENTS.md files larger than 64 KiB and omits instructions when none found", %{
      tmp_dir: tmp_dir
    } do
      sub = Path.join(tmp_dir, "sub")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "AGENTS.md"), String.duplicate("x", 65_537))

      env = Host.new(sub)
      assert {:ok, overrides} = Coding.bootstrap_agent(env, %{}, stop_dir: tmp_dir)
      refute Map.has_key?(overrides, "instructions")
    end

    test "bounds ancestor traversal to at most 25 parent hops" do
      deep_segments = Enum.map(1..30, &"d#{&1}")
      deep_cwd = "/" <> Path.join(deep_segments)

      files = %{
        ("/" <> Path.join(Enum.take(deep_segments, 2)) <> "/AGENTS.md") => "too far up",
        ("/" <> Path.join(Enum.take(deep_segments, 5)) <> "/AGENTS.md") => "at 25th parent hop",
        (deep_cwd <> "/AGENTS.md") => "leaf"
      }

      env = VirtualExecutionEnv.new(deep_cwd, files)
      assert {:ok, overrides} = Coding.bootstrap_agent(env, %{})
      assert overrides["instructions"] == "at 25th parent hop\n\nleaf"
    end
  end

  describe "apply_prepare_context/4 and safe_project_response/3 boundaries and unhappy paths" do
    defmodule EdgeHarness do
      @behaviour H.Harness

      @impl true
      def id, do: "edge"

      @impl true
      def descriptor, do: %{id: "edge", name: "Edge", description: "Edge test harness"}

      @impl true
      def tools(_opts \\ []), do: []

      @impl true
      def bootstrap_agent(_env, overrides \\ %{}, _opts \\ []), do: {:ok, overrides}

      @impl true
      def prepare_context(%{mode: :ok_exact_budget}, _opts) do
        {:ok,
         %{
           prepend_system: [String.duplicate("a", 16_384)],
           append_system: [String.duplicate("b", 8_192)],
           ephemeral_context: [String.duplicate("c", 8_192)]
         }}
      end

      def prepare_context(%{mode: :over_budget}, _opts) do
        {:ok,
         %{
           prepend_system: [String.duplicate("a", 16_384)],
           append_system: [String.duplicate("b", 16_385)]
         }}
      end

      def prepare_context(%{mode: {:return, val}}, _opts), do: val
      def prepare_context(%{mode: :raise_secret}, _opts), do: raise("leaked Bearer sk-secret-999")
      def prepare_context(%{mode: :throw_val}, _opts), do: throw(:bad_hook)

      def prepare_context(%{mode: {:hang_trap_exit, parent}}, _opts) do
        Process.flag(:trap_exit, true)
        send(parent, {:callback_started, self()})

        receive do
          :never -> {:ok, %{}}
        end
      end

      @impl true
      def project_response(%{mode: :raise}, _scope), do: raise("boom")
      def project_response(%{mode: :bad}, _scope), do: {:ok, %{bad_pid: self()}}

      def project_response(%{mode: :oversized}, _scope),
        do: {:ok, %{"blob" => String.duplicate("x", 5_000)}}

      def project_response(%{mode: :ok}, _scope), do: {:ok, %{"tag" => "clean", "n" => 42}}
    end

    test "enforces exact 32 KiB budget, preserves system message blocks, and rejects malformed contributions" do
      base_req = %{
        messages: [
          %{
            role: "system",
            content: [
              %{type: "text", text: "Base rule"},
              %{type: "cache_hint", ttl: "5m"}
            ]
          },
          %{role: "user", content: [%{type: "text", text: "Hi"}]}
        ]
      }

      assert {:ok, prepared} =
               Harness.apply_prepare_context(
                 EdgeHarness,
                 %{mode: :ok_exact_budget},
                 base_req,
                 []
               )

      [sys_msg, ephem_msg, user_msg] = prepared.messages
      assert sys_msg.role == "system"

      assert [%{type: "text", text: merged_sys}, %{type: "cache_hint", ttl: "5m"}] =
               sys_msg.content

      assert merged_sys =~ "Base rule"
      assert ephem_msg.role == "user"
      assert user_msg.role == "user"

      # 32,769 bytes fails closed with context_budget_exceeded
      assert {:error,
              %{code: "context_preparation_failed", retryable: false, message: budget_msg}} =
               Harness.apply_prepare_context(EdgeHarness, %{mode: :over_budget}, base_req, [])

      assert budget_msg =~ "32 KiB"

      # Also handles binary content on leading system message without crashing
      bin_sys_req = %{messages: [%{role: "system", content: "Binary system"}]}

      assert {:ok, %{messages: [%{content: [%{text: bin_merged}]}]}} =
               Harness.apply_prepare_context(
                 EdgeHarness,
                 %{mode: {:return, {:ok, %{append_system: ["Extra"]}}}},
                 bin_sys_req,
                 []
               )

      assert bin_merged == "Binary system\n\nExtra"

      # Malformed contribution shapes fail closed
      for bad <- [
            :not_a_tuple,
            {:ok, :not_a_map},
            {:ok, %{unknown_key: ["x"]}},
            {:ok, %{prepend_system: [123]}},
            {:ok, %{prepend_system: [<<0xFF>>]}}
          ] do
        assert {:error, %{code: "context_preparation_failed", retryable: false}} =
                 Harness.apply_prepare_context(EdgeHarness, %{mode: {:return, bad}}, base_req, [])
      end
    end

    test "redacts secrets on callback crash, kills trap_exit callbacks on timeout and caller death, and isolates project_response" do
      base_req = %{messages: []}

      assert {:error, %{code: "context_preparation_failed", message: msg}} =
               Harness.apply_prepare_context(EdgeHarness, %{mode: :raise_secret}, base_req, [])

      refute msg =~ "sk-secret-999"

      assert {:error, %{code: "context_preparation_failed"}} =
               Harness.apply_prepare_context(EdgeHarness, %{mode: :throw_val}, base_req, [])

      # Trapping callback is killed promptly on normal timeout
      assert {:error, %{code: "context_preparation_failed", message: timeout_msg}} =
               Harness.apply_prepare_context(
                 EdgeHarness,
                 %{mode: {:hang_trap_exit, self()}},
                 base_req,
                 prepare_context_timeout_ms: 30
               )

      assert timeout_msg =~ "timed out"
      assert_receive {:callback_started, cb_pid}
      cb_mon = Process.monitor(cb_pid)
      assert_receive {:DOWN, ^cb_mon, :process, ^cb_pid, _}, 500

      # Trapping callback is also killed promptly when caller process dies mid-hook
      parent = self()

      caller =
        spawn(fn ->
          _ =
            Harness.apply_prepare_context(
              EdgeHarness,
              %{mode: {:hang_trap_exit, parent}},
              base_req,
              prepare_context_timeout_ms: 5_000
            )
        end)

      assert_receive {:callback_started, cb_pid2}
      cb_mon2 = Process.monitor(cb_pid2)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^cb_mon2, :process, ^cb_pid2, _}, 500

      # safe_project_response fails open to :ignore on raise, runtime handles, or >4 KiB payloads
      assert Harness.safe_project_response(EdgeHarness, %{mode: :raise}, %{}) == :ignore
      assert Harness.safe_project_response(EdgeHarness, %{mode: :bad}, %{}) == :ignore
      assert Harness.safe_project_response(EdgeHarness, %{mode: :oversized}, %{}) == :ignore

      assert Harness.safe_project_response(EdgeHarness, %{mode: :ok}, %{}) ==
               {:ok, %{"tag" => "clean", "n" => 42}}
    end
  end
end
