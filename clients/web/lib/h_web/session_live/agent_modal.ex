defmodule HWeb.SessionLive.AgentModal do
  @moduledoc """
  Cohesive ephemeral UI state for the Agent settings dialog in `HWeb.SessionLive`.
  """

  @type t :: %__MODULE__{
          tab: String.t(),
          provider_filter: String.t() | nil,
          agents_file: map() | nil,
          codex_credits: map() | nil
        }

  defstruct tab: "agent",
            provider_filter: nil,
            agents_file: nil,
            codex_credits: nil
end
