defmodule HWeb.AgentSettings.SessionDraft do
  @moduledoc """
  Cohesive ephemeral UI state for the New Session dialog across `InboxLive`
  and `WorkspaceLive`.
  """

  @enforce_keys [:env_id, :cwd, :fields, :form]
  defstruct [
    :env_id,
    :cwd,
    :fields,
    :form,
    tab: "agent",
    agents: nil,
    codex_credits: nil,
    error: nil
  ]

  @type t :: %__MODULE__{
          env_id: String.t(),
          cwd: String.t(),
          tab: String.t(),
          fields: %{required(String.t()) => String.t()},
          form: Phoenix.HTML.Form.t(),
          agents: map() | nil,
          codex_credits: map() | nil,
          error: String.t() | nil
        }
end
