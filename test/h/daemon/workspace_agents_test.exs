defmodule H.Daemon.WorkspaceAgentsTest do
  use ExUnit.Case, async: true

  alias H.{Daemon.WorkspaceAgents, WorkspaceLease}

  setup do
    id = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "h-workspace-agents-#{id}")
    File.mkdir_p!(dir)
    lease = start_supervised!({WorkspaceLease, name: :"H.Test.AgentsLease.#{id}"})
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, opts: [workspace_lease: lease]}
  end

  describe "read/3" do
    test "reads an existing UTF-8 AGENTS.md and rejects symlinks or missing files", %{
      dir: dir,
      opts: opts
    } do
      assert {:error, :enoent} = WorkspaceAgents.read("host", dir, opts)

      agents_path = Path.join(dir, "AGENTS.md")
      File.write!(agents_path, "# Instructions\nBe concise.\n")

      assert {:ok, %{text: "# Instructions\nBe concise.\n", revision: rev}} =
               WorkspaceAgents.read("host", dir, opts)

      assert is_binary(rev)

      # Non-follow symlink protection
      other = Path.join(dir, "secret.txt")
      File.write!(other, "do not read")
      File.rm!(agents_path)
      File.ln_s!(other, agents_path)

      assert {:error, :symlink_not_followed} = WorkspaceAgents.read("host", dir, opts)
    end
  end

  describe "save/5" do
    test "saves with revision fencing and workspace writer lease", %{dir: dir, opts: opts} do
      agents_path = Path.join(dir, "AGENTS.md")
      File.write!(agents_path, "v1\n")

      assert {:ok, %{text: "v1\n", revision: rev1}} = WorkspaceAgents.read("host", dir, opts)

      # Busy lease blocks write
      lease = Keyword.fetch!(opts, :workspace_lease)
      canonical_dir = Path.expand(dir) |> realpath()
      assert :ok = WorkspaceLease.acquire(lease, {"host", canonical_dir}, :holder, self())

      assert {:error, :workspace_busy} =
               WorkspaceAgents.save("host", dir, rev1, "v2\n", opts)

      :ok = WorkspaceLease.release(lease, {"host", canonical_dir}, :holder)

      assert {:ok, rev2} = WorkspaceAgents.save("host", dir, rev1, "v2\n", opts)
      assert rev2 != rev1
      assert File.read!(agents_path) == "v2\n"

      # Stale revision rejected
      assert {:error, :file_changed} =
               WorkspaceAgents.save("host", dir, rev1, "v3\n", opts)

      assert File.read!(agents_path) == "v2\n"
    end
  end

  defp realpath(path) do
    case H.ExecutionEnv.canonical_path(H.ExecutionEnv.Host.new(path), ".") do
      {:ok, canonical} -> canonical
      _ -> path
    end
  end
end
