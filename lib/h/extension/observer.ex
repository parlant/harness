defmodule H.Extension.Observer do
  @moduledoc """
  Optional advisory post-commit observer behaviour for H extensions.

  Callbacks run asynchronously in a supervised bounded consumer process off
  `H.Session.Server` strictly after durable `Storage.commit/2` succeeds.
  Delivery is advisory (may drop under saturation) and receives only
  sanitized summaries without raw prompts, commands, or credentials.
  """

  @type command_committed_event :: %{
          required(:session_id) => String.t(),
          required(:conversation_id) => String.t(),
          required(:seq) => non_neg_integer(),
          required(:command) => String.t(),
          required(:receipt) => map()
        }

  @type work_settled_event :: %{
          required(:session_id) => String.t(),
          required(:conversation_id) => String.t(),
          required(:seq) => non_neg_integer(),
          required(:task_id) => String.t(),
          required(:task_kind) => String.t(),
          required(:outcome) => map()
        }

  @callback command_committed(command_committed_event()) :: any()
  @callback work_settled(work_settled_event()) :: any()
  @optional_callbacks command_committed: 1, work_settled: 1
end
