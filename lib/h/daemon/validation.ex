defmodule H.Daemon.Validation do
  @moduledoc """
  Boundary parameter, query, and command envelope validation for `H.Daemon`.
  """

  alias H.Schema

  @default_discovery_limit 200
  @max_discovery_limit 500
  @default_discovery_depth 32
  @max_discovery_depth 32
  @max_discovery_query_bytes 512

  @default_read_file_limit 200
  @max_read_file_limit 2_000
  @default_read_file_bytes 51_200
  @max_read_file_bytes 65_536

  @signal_topic_regex ~r/\A[a-zA-Z0-9:._-]{1,80}\z/
  @preset_id_regex ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  @max_signal_payload_bytes 16_384

  def parse_bool_param(val, default) do
    case Schema.parse_query_bool(val) do
      {:ok, bool} -> bool
      {:error, _} -> default
    end
  end

  def parse_strict_bool(val, default, _field) when val in [nil, ""], do: {:ok, default}

  def parse_strict_bool(val, _default, field) do
    case Schema.parse_query_bool(val) do
      {:ok, bool} -> {:ok, bool}
      {:error, _} -> {:error, {:bad_request, "invalid #{field}"}}
    end
  end

  def drop_blank_optional(map, keys) do
    Enum.reduce(keys, map, fn k, acc ->
      if Map.get(acc, k) in [nil, ""], do: Map.delete(acc, k), else: acc
    end)
  end

  def validate_sid_or_not_found(session_id) do
    case Schema.validate_session_id(session_id) do
      {:ok, sid} -> {:ok, sid}
      {:error, _} -> {:error, :not_found}
    end
  end

  def ensure_not_quarantined(%{status: "quarantined"} = entry) do
    {:error, {:quarantined, entry.quarantine_reason || "quarantined"}}
  end

  def ensure_not_quarantined(_entry), do: :ok

  def parse_cid(cid) do
    case Schema.parse_pos_int(cid) do
      {:ok, id} -> {:ok, id}
      {:error, reason} -> {:error, {:bad_request, "conversation_id: #{reason}"}}
    end
  end

  def parse_last_event_id(nil), do: {:ok, nil}
  def parse_last_event_id(""), do: {:ok, nil}
  def parse_last_event_id(val) when is_integer(val) and val >= 0, do: {:ok, val}

  def parse_last_event_id(val) when is_binary(val) do
    if Regex.match?(~r/^\d+$/, val) do
      {:ok, String.to_integer(val)}
    else
      {:error, {:bad_request, "last_event_id must be a non-negative integer"}}
    end
  end

  def parse_last_event_id(_),
    do: {:error, {:bad_request, "last_event_id must be a non-negative integer"}}

  def parse_scan_query(params) do
    with {:ok, order} <- parse_order(Schema.get_field(params, :order)),
         {:ok, cursor} <- parse_optional_pos_int(Schema.get_field(params, :cursor), "cursor"),
         {:ok, limit} <- parse_limit(Schema.get_field(params, :limit)) do
      base = %{order: order, limit: limit}
      query = if is_nil(cursor), do: base, else: Map.put(base, :cursor, cursor)
      {:ok, query}
    end
  end

  def validate_create_session_params(params) do
    with {:ok, validated} <-
           Schema.validate_map(params, [
             {:session_id, :session_id, blank_as_missing: true},
             {:env_id, :non_empty_string},
             {:harness_id, :non_empty_string},
             {:cwd, :abs_path, required: true},
             {:title, :title, nullable: true},
             {:parent,
              {:map,
               [
                 {:session_id, :session_id, required: true},
                 {:conversation_id, :pos_int},
                 {:at_entry_id, :pos_int, nullable: true},
                 {:task_id, :pos_int, nullable: true}
               ]}, nullable: true},
             {:role, :role, nullable: true},
             {:tags, :session_tags},
             {:agent, :map},
             {:request_id, :non_empty_string}
           ]),
         {:ok, agent_opts} <- validate_optional_agent(Map.get(validated, :agent)) do
      {:ok, validated, agent_opts}
    else
      {:error, reason} when is_binary(reason) -> {:error, {:bad_request, reason}}
      {:error, _} = err -> err
    end
  end

  def validate_optional_agent(nil), do: {:ok, nil}

  def validate_optional_agent(agent) when is_map(agent) do
    with {:ok, base} <-
           Schema.validate_map(agent, [
             {:model, :string, required: false, nullable: true},
             {:thinking, :string, required: false, nullable: true},
             {:system_prompt, :string, required: false, nullable: true},
             {:instructions, :string, required: false, nullable: true},
             {:tools, {:list, :string}, required: false},
             {:budget, :map, required: false, nullable: true},
             {:approval_policy, :any, required: false}
           ]),
         {:ok, base} <- validate_agent_budget_field(base),
         {:ok, base} <- validate_agent_approval_policy_field(base) do
      {:ok, base}
    end
  end

  def validate_optional_agent(_), do: {:error, "agent: must be a map"}

  def validate_envelope(raw) do
    with {:ok, env} <-
           Schema.validate_map(raw, [
             {:version, {:literal, 1}, required: true},
             {:request_id, :non_empty_string, required: true},
             {:command,
              {:enum,
               [
                 "submit",
                 "fork",
                 "fork_and_submit",
                 "configure",
                 "abort",
                 "approve_tool",
                 "workspace_wait",
                 "withdraw",
                 "rename",
                 "user_shell",
                 "compact",
                 "workspace"
               ]}, required: true},
             {:conversation_id, :pos_int, required: true},
             {:args, :map, default: %{}}
           ]),
         {:ok, validated_args} <- validate_command_args(env.command, env.args) do
      {:ok, %{env | args: validated_args}}
    else
      {:error, reason} when is_binary(reason) -> {:error, {:bad_request, reason}}
    end
  end

  def parse_list_files_params(params) do
    with {:ok, env_id} <- parse_required_env_id(Schema.get_field(params, :env_id)),
         {:ok, cwd} <- parse_required_abs_cwd(Schema.get_field(params, :cwd)),
         {:ok, query} <- parse_optional_query(Schema.get_field(params, :query)),
         {:ok, include_hidden} <-
           parse_strict_bool(
             Schema.get_field(params, :include_hidden),
             false,
             "include_hidden"
           ),
         {:ok, include_dirs} <-
           parse_strict_bool(
             Schema.get_field(params, :include_dirs),
             true,
             "include_dirs"
           ),
         {:ok, exclude} <- parse_exclude_list(Schema.get_field(params, :exclude)),
         {:ok, limit} <-
           parse_bounded_int(
             Schema.get_field(params, :limit),
             @default_discovery_limit,
             1,
             @max_discovery_limit,
             "limit"
           ),
         {:ok, max_depth} <-
           parse_bounded_int(
             Schema.get_field(params, :max_depth),
             @default_discovery_depth,
             1,
             @max_discovery_depth,
             "max_depth"
           ) do
      {:ok,
       %{
         env_id: env_id,
         cwd: cwd,
         query: query,
         include_hidden: include_hidden,
         include_dirs: include_dirs,
         exclude: exclude,
         limit: limit,
         max_depth: max_depth
       }}
    end
  end

  def parse_read_file_params(params) do
    with {:ok, env_id} <- parse_required_env_id(Schema.get_field(params, :env_id)),
         {:ok, cwd} <- parse_required_abs_cwd(Schema.get_field(params, :cwd)),
         {:ok, path} <- parse_required_file_path(Schema.get_field(params, :path)),
         {:ok, offset} <-
           parse_bounded_int(Schema.get_field(params, :offset), 1, 1, 10_000_000, "offset"),
         {:ok, limit} <-
           parse_bounded_int(
             Schema.get_field(params, :limit),
             @default_read_file_limit,
             1,
             @max_read_file_limit,
             "limit"
           ),
         {:ok, max_bytes} <-
           parse_bounded_int(
             Schema.get_field(params, :max_bytes),
             @default_read_file_bytes,
             1,
             @max_read_file_bytes,
             "max_bytes"
           ) do
      {:ok,
       %{
         env_id: env_id,
         cwd: cwd,
         path: path,
         offset: offset,
         limit: limit,
         max_bytes: max_bytes
       }}
    end
  end

  def validate_fork_session_params(params) when is_map(params) do
    case Schema.validate_map(params, [
           {:session_id, :session_id, blank_as_missing: true},
           {:env_id, :non_empty_string, blank_as_missing: true},
           {:cwd, :abs_path, required: true},
           {:conversation_id, :pos_int, blank_as_missing: true},
           {:at_entry_id, :pos_int, blank_as_missing: true},
           {:title, :title, nullable: true}
         ]) do
      {:ok, validated} -> {:ok, validated}
      {:error, reason} -> {:error, {:bad_request, reason}}
    end
  end

  def validate_signal_params(params) when is_map(params) do
    with {:ok, validated} <-
           Schema.validate_map(params, [
             {:request_id, {:string, min_bytes: 1, max_bytes: 128, no_nul: true}, required: true},
             {:topic,
              {:string,
               pattern: @signal_topic_regex, pattern_message: "must match [a-zA-Z0-9:._-]{1,80}"},
              required: true},
             {:payload, :any}
           ]),
         {:ok, payload} <- validate_signal_payload(Map.get(validated, :payload)) do
      {:ok,
       %{
         request_id: validated.request_id,
         topic: validated.topic,
         payload: payload
       }}
    else
      {:error, reason} when is_binary(reason) -> {:error, {:bad_request, reason}}
    end
  end

  def validate_signal_params(_), do: {:error, {:bad_request, "expected a map"}}

  # Internal command & query validators

  defp parse_order(nil), do: {:ok, :desc}
  defp parse_order("desc"), do: {:ok, :desc}
  defp parse_order(:desc), do: {:ok, :desc}
  defp parse_order("asc"), do: {:ok, :asc}
  defp parse_order(:asc), do: {:ok, :asc}
  defp parse_order(_), do: {:error, {:bad_request, "order must be \"asc\" or \"desc\""}}

  defp parse_optional_pos_int(nil, _field), do: {:ok, nil}
  defp parse_optional_pos_int("", _field), do: {:ok, nil}

  defp parse_optional_pos_int(val, field) do
    case Schema.parse_pos_int(val) do
      {:ok, n} -> {:ok, n}
      {:error, reason} -> {:error, {:bad_request, "#{field}: #{reason}"}}
    end
  end

  defp parse_limit(nil), do: {:ok, 50}
  defp parse_limit(""), do: {:ok, 50}

  defp parse_limit(val) do
    case Schema.parse_pos_int(val) do
      {:ok, n} when n >= 1 and n <= 200 -> {:ok, n}
      {:ok, _} -> {:error, {:bad_request, "limit must be between 1 and 200"}}
      {:error, reason} -> {:error, {:bad_request, "limit: #{reason}"}}
    end
  end

  defp validate_command_args("submit", raw_args) do
    with {:ok, base} <-
           Schema.validate_map(raw_args, [
             {:type, {:enum, ["input", "continue", "write"]}, required: true}
           ]) do
      case base.type do
        "input" ->
          with {:ok, args} <-
                 Schema.validate_map(raw_args, [
                   {:type, {:literal, "input"}, required: true},
                   {:content, :any, required: true},
                   {:when_busy, {:enum, ["follow_up", "steer", "reject"]}, default: "follow_up"},
                   {:when_idle, {:enum, ["start", "reject"]}, default: "start"}
                 ]),
               :ok <- validate_content(args.content) do
            {:ok, args}
          end

        "continue" ->
          {:ok, %{type: "continue"}}

        "write" ->
          Schema.validate_map(raw_args, [
            {:type, {:literal, "write"}, required: true},
            {:kind, :non_empty_string, default: "user"},
            {:content, :any, required: false},
            {:data, :map, required: false}
          ])
      end
    end
  end

  defp validate_command_args("fork", raw_args) do
    Schema.validate_map(raw_args, [
      {:at_entry_id, :pos_int, required: true}
    ])
  end

  defp validate_command_args("fork_and_submit", raw_args) do
    with {:ok, args} <-
           Schema.validate_map(raw_args, [
             {:at_entry_id, :pos_int, required: true},
             {:content, :any, required: true},
             {:when_busy, {:enum, ["follow_up", "steer", "reject"]}, default: "follow_up"},
             {:when_idle, {:enum, ["start", "reject"]}, default: "start"}
           ]),
         :ok <- validate_content(args.content) do
      {:ok, args}
    end
  end

  defp validate_command_args("configure", raw_args) do
    with {:ok, args} <-
           Schema.validate_map(raw_args, [
             {:model, :string, required: false, nullable: true},
             {:thinking, :string, required: false, nullable: true},
             {:system_prompt, :string, required: false, nullable: true},
             {:instructions, :string, required: false, nullable: true},
             {:tools, {:list, :string}, required: false},
             {:budget, :map, required: false, nullable: true},
             {:approval_policy, :any, required: false},
             {:expected_seq, {:int, min: 0}, required: false, nullable: true}
           ]),
         {:ok, args} <- validate_agent_budget_field(args),
         {:ok, args} <- validate_agent_approval_policy_field(args) do
      {:ok, args}
    end
  end

  defp validate_command_args("approve_tool", raw_args) do
    Schema.validate_map(raw_args, [
      {:task_id, :pos_int, required: true},
      {:decision, {:enum, ["allow", "deny"]}, required: true},
      {:reason, :string, required: false, nullable: true}
    ])
  end

  defp validate_command_args("workspace_wait", raw_args) do
    Schema.validate_map(raw_args, [
      {:action, {:enum, ["cancel", "stop_holder"]}, required: true},
      {:task_id, :pos_int, required: true},
      {:lease_id, :non_empty_string, required: true}
    ])
  end

  defp validate_command_args("abort", raw_args) do
    Schema.validate_map(raw_args, [
      {:task_id, :pos_int, required: false, nullable: true},
      {:reason, :string, required: false, nullable: true}
    ])
  end

  defp validate_command_args("withdraw", raw_args) do
    Schema.validate_map(raw_args, [
      {:submission_ids, {:list, :pos_int, min_length: 1, uniq: true}, required: true}
    ])
  end

  defp validate_command_args("rename", raw_args) do
    Schema.validate_map(raw_args, [
      {:title, :title, required: true, nullable: true},
      {:expected_seq, {:int, min: 0}, nullable: true}
    ])
  end

  defp validate_command_args("user_shell", raw_args) do
    H.Session.UserShell.validate_args(raw_args)
  end

  defp validate_command_args("compact", raw_args) do
    H.Session.Compaction.validate_args(raw_args)
  end

  defp validate_command_args("workspace", raw_args) when is_map(raw_args) do
    case Schema.get_field(raw_args, :action) do
      "apply_preset" ->
        Schema.validate_map(raw_args, [
          {:action, {:literal, "apply_preset"}, required: true},
          {:preset_id,
           {:string,
            pattern: @preset_id_regex, pattern_message: "must be a valid preset identifier"},
           required: true}
        ])

      _ ->
        H.WorkspaceLayout.validate_action_args(raw_args)
    end
  end

  defp validate_command_args("workspace", _raw_args) do
    {:error, "workspace args must be a map"}
  end

  defp validate_content(text) when is_binary(text) and byte_size(text) > 0, do: :ok

  defp validate_content(blocks) when is_list(blocks) and blocks != [] do
    if Enum.all?(blocks, &(is_map(&1) or is_binary(&1))) do
      :ok
    else
      {:error, "content items must be maps or strings"}
    end
  end

  defp validate_content(_), do: {:error, "content must be a non-empty string or block list"}

  defp parse_required_env_id(val) when is_binary(val) do
    if String.trim(val) == "" or String.contains?(val, <<0>>) do
      {:error, {:bad_request, "env_id is required"}}
    else
      {:ok, val}
    end
  end

  defp parse_required_env_id(_), do: {:error, {:bad_request, "env_id is required"}}

  defp parse_required_abs_cwd(val) when is_binary(val) do
    if val != "" and String.starts_with?(val, "/") and not String.contains?(val, <<0>>) do
      {:ok, val}
    else
      {:error, {:bad_request, "cwd must be an absolute path"}}
    end
  end

  defp parse_required_abs_cwd(_), do: {:error, {:bad_request, "cwd must be an absolute path"}}

  defp parse_required_file_path(val) when is_binary(val) do
    cond do
      String.trim(val) == "" ->
        {:error, {:bad_request, "path is required"}}

      String.contains?(val, <<0>>) ->
        {:error, {:bad_request, "invalid path"}}

      val == "~" or String.starts_with?(val, "~/") ->
        {:error, {:forbidden, "path outside workspace"}}

      true ->
        {:ok, val}
    end
  end

  defp parse_required_file_path(_), do: {:error, {:bad_request, "path is required"}}

  defp parse_optional_query(nil), do: {:ok, nil}
  defp parse_optional_query(""), do: {:ok, nil}

  defp parse_optional_query(val) when is_binary(val) do
    cond do
      String.contains?(val, <<0>>) ->
        {:error, {:bad_request, "query contains invalid bytes"}}

      byte_size(val) > @max_discovery_query_bytes ->
        {:error, {:bad_request, "query exceeds #{@max_discovery_query_bytes} bytes"}}

      true ->
        {:ok, val}
    end
  end

  defp parse_optional_query(_), do: {:error, {:bad_request, "query must be a string"}}

  defp parse_exclude_list(nil), do: {:ok, []}
  defp parse_exclude_list(""), do: {:ok, []}

  defp parse_exclude_list(val) when is_binary(val) do
    val
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> parse_exclude_list()
  end

  defp parse_exclude_list(items) when is_list(items) do
    if Enum.all?(items, fn item ->
         is_binary(item) and item != "" and not String.contains?(item, ["/", <<0>>])
       end) do
      {:ok, items}
    else
      {:error, {:bad_request, "invalid exclude"}}
    end
  end

  defp parse_exclude_list(_), do: {:error, {:bad_request, "invalid exclude"}}

  defp parse_bounded_int(nil, default, _min, _max, _field), do: {:ok, default}
  defp parse_bounded_int("", default, _min, _max, _field), do: {:ok, default}

  defp parse_bounded_int(val, _default, min, max, field) do
    case Schema.parse_pos_int(val) do
      {:ok, n} when n >= min and n <= max -> {:ok, n}
      {:ok, _} -> {:error, {:bad_request, "#{field} must be between #{min} and #{max}"}}
      {:error, reason} -> {:error, {:bad_request, "#{field}: #{reason}"}}
    end
  end

  defp validate_agent_budget_field(%{budget: nil} = map), do: {:ok, map}

  defp validate_agent_budget_field(%{budget: budget} = map) when is_map(budget) do
    with {:ok, parsed} <-
           Schema.validate_map(budget, [
             {:max_turns, :pos_int, nullable: true},
             {:max_cost_usd, {:float, gt: 0}, nullable: true},
             {:max_elapsed_ms, :pos_int, nullable: true}
           ]) do
      clean = Schema.to_json_map(parsed, omit_nil: true)
      {:ok, %{map | budget: if(map_size(clean) == 0, do: nil, else: clean)}}
    end
  end

  defp validate_agent_budget_field(map), do: {:ok, map}

  defp validate_agent_approval_policy_field(%{approval_policy: policy} = map) do
    case policy do
      p when p in ["never", "mutating"] ->
        {:ok, map}

      tools when is_list(tools) ->
        if Enum.all?(tools, &(is_binary(&1) and String.trim(&1) != "")) do
          {:ok, %{map | approval_policy: Enum.uniq(tools)}}
        else
          {:error,
           "approval_policy: must be \"never\", \"mutating\", or a list of tool name strings"}
        end

      _ ->
        {:error,
         "approval_policy: must be \"never\", \"mutating\", or a list of tool name strings"}
    end
  end

  defp validate_agent_approval_policy_field(map), do: {:ok, map}

  defp validate_signal_payload(nil), do: {:ok, nil}

  defp validate_signal_payload(payload) do
    if is_map(payload) or is_list(payload) or is_binary(payload) or is_number(payload) or
         is_boolean(payload) do
      encoded =
        IO.iodata_to_binary(JSON.encode_to_iodata!(Schema.to_json_map(payload)))

      if byte_size(encoded) <= @max_signal_payload_bytes do
        {:ok, JSON.decode!(encoded)}
      else
        {:error, "payload: exceeds #{@max_signal_payload_bytes} bytes"}
      end
    else
      {:error, "payload: must be valid JSON"}
    end
  rescue
    _ -> {:error, "payload: must be valid JSON"}
  end
end
