defmodule H.Session.Server.Worker do
  @moduledoc """
  Transient runtime handle for one supervised in-flight attempt (`:generation`,
  `:compaction`, `:tool_call`, or `:user_shell`) owned by `H.Session.Server`.
  """

  @type kind :: :generation | :compaction | :tool_call | :user_shell

  @enforce_keys [:task_id, :conv_id, :kind, :pid, :monitor_ref, :started_at, :deadline_mono_ms]
  defstruct [
    :task_id,
    :conv_id,
    :kind,
    :pid,
    :monitor_ref,
    :started_at,
    :deadline_mono_ms,
    code_mode_calls: 0,
    code_mode_call_pids: %{},
    abort_ref: nil
  ]

  @type t :: %__MODULE__{
          task_id: pos_integer(),
          conv_id: pos_integer(),
          kind: kind(),
          pid: pid(),
          monitor_ref: reference(),
          started_at: integer(),
          deadline_mono_ms: integer(),
          code_mode_calls: non_neg_integer(),
          code_mode_call_pids: %{optional(pid()) => true},
          abort_ref: nil | reference()
        }
end
