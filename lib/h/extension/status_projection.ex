defmodule H.Extension.StatusProjection do
  @moduledoc """
  Optional read-only status projection behaviour for H extensions.

  `project/1` inspects cached extension state without making provider I/O calls
  and returns either `:omit` or `{:ok, scalar_map, max_age_ms}`.
  """

  @type scope :: %{
          required(:session_id) => String.t(),
          required(:conversation_id) => String.t(),
          required(:model) => nil | String.t()
        }

  @callback project(scope()) :: :omit | {:ok, map(), pos_integer()}
end
