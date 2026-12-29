defmodule H.CodeMode.ExecutionView do
  @moduledoc """
  Read-only historical projection of retired durable Code Mode plans.

  Dependency edges describe the old sequential plan, not live execution, history
  ancestry, supervision or cancellation authority. This module cannot resume work.
  """

  @doc "Projects a Code Mode plan parent task and task map into a plain-data sequential DAG."
  @spec build(H.Task.t() | map(), %{optional(pos_integer()) => H.Task.t() | map()}) :: map()
  def build(parent, tasks) do
    children =
      Enum.map(Enum.take(parent.checkpoint["code_child_ids"] || [], 64), &Map.fetch!(tasks, &1))

    nodes =
      Enum.map(children, fn child ->
        outcome = child.outcome || %{}

        %{
          "id" => to_string(child.id),
          "label" => child.checkpoint["label"],
          "function" => child.checkpoint["function"],
          "status" => child.status,
          "outcome" => outcome_label(child, outcome),
          "entry_id" => if(outcome["entry_id"], do: to_string(outcome["entry_id"]))
        }
      end)

    edges =
      nodes
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [a, b] ->
        %{"from" => a["id"], "to" => b["id"], "kind" => "depends_on"}
      end)

    %{
      "version" => 1,
      "parent_task_id" => to_string(parent.id),
      "status" => parent.status,
      "nodes" => nodes,
      "edges" => edges
    }
  end

  @doc "Attaches `details[\"execution\"]` to a completed outer Code Mode plan result."
  @spec attach(map(), H.Task.t() | map(), %{optional(pos_integer()) => H.Task.t() | map()}) ::
          map()
  def attach(out, task, tasks) do
    if task.checkpoint["code_plan"] do
      put_in(out, [:details, "execution"], build(%{task | status: "terminal"}, tasks))
    else
      out
    end
  end

  defp outcome_label(%{cancelled: true}, _), do: "cancelled"

  defp outcome_label(%{status: "terminal"}, %{"diagnostic" => reason}) when is_binary(reason),
    do: reason

  defp outcome_label(%{status: "terminal"}, %{"status" => status}), do: status
  defp outcome_label(%{status: "terminal"}, %{"is_error" => true}), do: "failed"
  defp outcome_label(%{status: "terminal"}, _), do: "completed"
  defp outcome_label(_, _), do: nil
end
