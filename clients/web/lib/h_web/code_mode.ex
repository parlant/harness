defmodule HWeb.CodeMode do
  @moduledoc "Bounded, text-only execution evidence for the Code Mode tool inspector."
  use Phoenix.Component

  @node_fields [
    {:id, :string, required: true},
    {:label, :string, required: true},
    {:function, :string, required: true},
    {:status, :string, required: true},
    {:outcome, :string, nullable: true, default: nil},
    {:entry_id, :string, nullable: true, default: nil}
  ]
  @execution_fields [
    {:version, {:literal, 1}, required: true},
    {:parent_task_id, :string, required: true},
    {:status, :string, required: true},
    {:nodes, {:list, {:map, @node_fields}, max_length: 64}, required: true}
  ]

  @doc "Validates and extracts `details[\"execution\"]` for `\"code\"` tool results."
  @spec execution(term(), term()) :: map() | nil
  def execution("code", %{"details" => %{"execution" => execution}}) do
    case H.Schema.validate_map(execution, @execution_fields) do
      {:ok, view} -> view
      {:error, _} -> nil
    end
  end

  def execution(_, _), do: nil

  @doc "Renders the accessible sequential Code Mode execution evidence table."
  attr :execution, :map, required: true

  @spec table(map()) :: Phoenix.LiveView.Rendered.t()
  def table(assigns) do
    ~H"""
    <div
      class="code-execution max-h-96 overflow-auto text-sm break-words"
      role="region"
      aria-label="Code execution evidence"
      tabindex="0"
    >
      <table class="table w-full table-fixed">
        <caption class="text-left">
          Code execution · {@execution.status} · parent task {@execution.parent_task_id}
        </caption>
        <thead>
          <tr>
            <th scope="col">Step</th>
            <th scope="col">Function</th>
            <th scope="col">Status</th>
            <th scope="col">Outcome</th>
            <th scope="col">Artifact entry</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={node <- @execution.nodes}>
            <th scope="row">{node.label} <span class="mono">({node.id})</span></th>
            <td class="mono">{node.function}</td>
            <td>{node.status}</td>
            <td>{node.outcome || "—"}</td>
            <td>
              <button
                :if={node.entry_id}
                type="button"
                class="btn btn-sm mono"
                phx-click="inspect_tool"
                phx-value-result_entry={node.entry_id}
                aria-label={"Inspect artifact entry #{node.entry_id} for #{node.label}"}
              >
                #{node.entry_id}
              </button>
              <span :if={is_nil(node.entry_id)}>—</span>
            </td>
          </tr>
        </tbody>
      </table>
      <p :if={@execution.nodes == []} class="muted">No execution steps recorded.</p>
    </div>
    """
  end
end
