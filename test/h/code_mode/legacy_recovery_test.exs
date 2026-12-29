defmodule H.CodeMode.LegacyRecoveryTest do
  use ExUnit.Case, async: true

  alias H.{Storage, Task}
  alias H.Session.CodeMode

  test "legacy plans and every unfinished child interrupt regardless of phase or replay safety" do
    for phase <- ["code_plan", "code_reduce"], status <- ["pending", "waiting", "running"] do
      parent =
        Task.new(%{
          id: 20,
          kind: "tool_call",
          owner: {:task, 10},
          status: status,
          checkpoint: %{
            "name" => "code",
            "call_id" => "outer",
            "conversation_id" => 1,
            "phase" => phase,
            "replay" => "unsafe",
            "code_plan" => %{"operations" => []},
            "code_child_ids" => [21, 22, 23]
          }
        })

      children =
        for {id, child_status, name} <- [
              {21, "pending", "write"},
              {22, "running", "read"},
              {23, "waiting", "wait_signal"}
            ] do
          Task.new(%{
            id: id,
            kind: "tool_call",
            owner: {:task, 20},
            status: child_status,
            checkpoint: %{
              "name" => name,
              "call_id" => "inner-#{id}",
              "conversation_id" => 1,
              "code_parent_id" => 20,
              "replay" => "safe",
              "phase" => "execute"
            }
          })
        end

      {:ok, store} = Storage.open(H.Storage.Memory)

      state = %{
        store: store,
        tasks: Map.new([parent | children], &{&1.id, &1}),
        docs: %{1 => %{"live" => %{"tools" => %{}}}},
        conversations: %{1 => %{id: 1, entry_ids: []}},
        tools: %{
          "read" => H.Tools.Read,
          "write" => H.Tools.Write,
          "wait_signal" => H.Tools.WaitSignal
        }
      }

      {writes, recovered} = CodeMode.interrupt_legacy(state, 100)

      assert Enum.all?(recovered.tasks, fn {_, task} ->
               task.status == "terminal" and task.outcome["diagnostic"] == "interrupted"
             end)

      assert Enum.count(writes, &match?({:append_entry, _}, &1)) == 4
      assert {[], ^recovered} = CodeMode.interrupt_legacy(recovered, 101)

      for task <- Map.values(state.tasks) do
        assert {:error, "interrupted", _} = CodeMode.admission_error(task, state, 1)
      end
    end
  end
end
