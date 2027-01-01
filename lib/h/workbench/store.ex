defmodule H.Workbench.Store do
  @moduledoc false

  alias H.{Schema, WorkspaceLayout, WorkspacePresets}

  @filename "workbench.json"
  @version 1
  @workbench_id_regex ~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}\z/
  @preset_id_regex ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  @max_file_bytes 1_048_576
  @preserved_entry_pane_kinds ~w(settings agent_settings)

  @type instance :: %{
          id: String.t(),
          seq: non_neg_integer(),
          active_session_id: String.t() | nil,
          active_conversation_id: String.t() | nil,
          layout: WorkspaceLayout.t(),
          persisted?: boolean(),
          updated_at: integer()
        }

  @spec valid_id?(term()) :: boolean()
  def valid_id?(value), do: is_binary(value) and Regex.match?(@workbench_id_regex, value)

  @spec validate_id(term()) :: {:ok, String.t()} | {:error, {:bad_request, String.t()}}
  def validate_id(id) when is_binary(id) do
    if valid_id?(id) do
      {:ok, id}
    else
      {:error, {:bad_request, "invalid workbench_id"}}
    end
  end

  def validate_id(_), do: {:error, {:bad_request, "workbench_id must be a string"}}

  @spec load_default(Path.t() | nil, WorkspaceLayout.t() | nil) :: instance()
  def load_default(data_dir, migrated_layout \\ nil) do
    now = System.system_time(:millisecond)

    case read_persisted(data_dir) do
      {:ok, instance} ->
        instance

      :missing ->
        build_initial_default(data_dir, migrated_layout, now)
    end
  end

  @spec persist_default(Path.t() | nil, instance()) :: :ok | {:error, term()}
  def persist_default(nil, _instance), do: :ok

  def persist_default(data_dir, instance) when is_binary(data_dir) and is_map(instance) do
    path = Path.join(data_dir, @filename)
    unique = System.unique_integer([:positive, :monotonic])
    tmp_path = Path.join(data_dir, "#{@filename}.#{unique}.tmp")

    payload = %{
      "version" => @version,
      "seq" => instance.seq,
      "active_session_id" => instance.active_session_id,
      "active_conversation_id" => instance.active_conversation_id,
      "layout" => instance.layout,
      "updated_at" => instance.updated_at
    }

    with :ok <- File.mkdir_p(data_dir),
         iodata = JSON.encode_to_iodata!(payload),
         {:ok, fd} <- :file.open(tmp_path, [:raw, :binary, :write]),
         write_res = write_and_sync(fd, iodata),
         :ok <- :file.close(fd),
         :ok <- write_res,
         :ok <- File.rename(tmp_path, path) do
      :ok
    else
      {:error, _} = err ->
        _ = File.rm(tmp_path)
        err
    end
  end

  @spec to_wire(instance()) :: map()
  def to_wire(instance) when is_map(instance) do
    %{
      "version" => @version,
      "workbench_id" => instance.id,
      "seq" => instance.seq,
      "active_session_id" => instance.active_session_id,
      "active_conversation_id" => instance.active_conversation_id,
      "layout" => instance.layout,
      "updated_at" => instance.updated_at
    }
  end

  @spec encode_frame(instance(), String.t()) :: binary()
  def encode_frame(instance, type) when type in ["snapshot", "update"] do
    instance
    |> to_wire()
    |> Map.put("type", type)
    |> JSON.encode_to_iodata!()
    |> IO.iodata_to_binary()
  end

  @spec clone_instance(instance(), String.t()) :: instance()
  def clone_instance(source, new_id) when is_map(source) and is_binary(new_id) do
    %{
      id: new_id,
      seq: 1,
      active_session_id: source.active_session_id,
      active_conversation_id: source.active_conversation_id,
      layout: source.layout,
      persisted?: source.persisted?,
      updated_at: System.system_time(:millisecond)
    }
  end

  @spec bind_session(instance(), String.t(), String.t() | integer() | nil, keyword()) ::
          {:ok, instance(), boolean()} | {:error, {:bad_request, String.t()}}
  def bind_session(instance, session_id, raw_cid, opts \\ [])

  def bind_session(instance, session_id, raw_cid, opts)
      when is_map(instance) and is_binary(session_id) and session_id != "" do
    cid = normalize_cid(raw_cid, "1")
    preserve_settings? = Keyword.get(opts, :preserve_settings_focus, true)
    data_dir = Keyword.get(opts, :data_dir)
    base_layout = base_layout_for_session_bind(instance, data_dir)

    with {:ok, next_layout} <-
           ensure_session_chat_pane(base_layout, instance, session_id, cid, preserve_settings?) do
      changed? =
        next_layout != instance.layout or
          instance.active_session_id != session_id or
          instance.active_conversation_id != cid

      if changed? do
        next = %{
          instance
          | seq: instance.seq + 1,
            active_session_id: session_id,
            active_conversation_id: cid,
            layout: next_layout,
            persisted?: true,
            updated_at: System.system_time(:millisecond)
        }

        {:ok, next, true}
      else
        {:ok, instance, false}
      end
    end
  end

  def bind_session(_instance, _sid, _cid, _opts),
    do: {:error, {:bad_request, "session_id must be a non-empty string"}}

  @spec apply_action(instance(), map(), keyword()) ::
          {:ok, instance(), boolean()} | {:error, {:bad_request, String.t()} | :not_found}
  def apply_action(instance, raw_args, opts \\ [])

  def apply_action(instance, raw_args, opts) when is_map(instance) and is_map(raw_args) do
    action = Schema.get_field(raw_args, :action)
    dispatch_action(action, instance, raw_args, opts)
  end

  def apply_action(_instance, _raw_args, _opts),
    do: {:error, {:bad_request, "workbench action must be a map"}}

  @spec matches_session?(instance(), String.t(), String.t() | nil) ::
          :exact | :session | :none
  def matches_session?(instance, session_id, cid)
      when is_map(instance) and is_binary(session_id) do
    cond do
      instance.active_session_id == session_id and
          (is_nil(cid) or instance.active_conversation_id == cid) ->
        :exact

      instance.active_session_id == session_id ->
        :session

      has_chat_pane_for_session?(instance.layout, instance, session_id) ->
        :session

      true ->
        :none
    end
  end

  # Private action dispatchers

  defp dispatch_action("bind_session", instance, raw_args, opts) do
    case Schema.validate_map(raw_args, [
           {:action, {:literal, "bind_session"}, required: true},
           {:session_id, :session_id, required: true},
           {:conversation_id, :any, default: "1"},
           {:preserve_settings_focus, :boolean, default: true}
         ]) do
      {:ok, parsed} ->
        bind_opts =
          Keyword.put(opts, :preserve_settings_focus, parsed.preserve_settings_focus)

        bind_session(instance, parsed.session_id, parsed.conversation_id, bind_opts)

      {:error, reason} ->
        {:error, {:bad_request, reason}}
    end
  end

  defp dispatch_action("clear_session", instance, _raw_args, _opts) do
    next_layout = close_all_chat_panes(instance.layout)

    changed? =
      next_layout != instance.layout or not is_nil(instance.active_session_id)

    if changed? do
      {:ok,
       %{
         instance
         | seq: instance.seq + 1,
           active_session_id: nil,
           active_conversation_id: nil,
           layout: next_layout,
           persisted?: true,
           updated_at: System.system_time(:millisecond)
       }, true}
    else
      {:ok, instance, false}
    end
  end

  defp dispatch_action("apply_preset", instance, raw_args, opts) do
    with {:ok, %{preset_id: preset_id}} <- validate_apply_preset_args(raw_args),
         {:ok, preset} <- WorkspacePresets.get_preset(preset_id, opts),
         {:ok, applied} <- WorkspaceLayout.apply_preset(instance.layout, preset) do
      hydrated = rehydrate_active_chat_params(applied, instance)
      commit_layout_transition(instance, hydrated)
    else
      {:error, :not_found} -> {:error, :not_found}
      {:error, {:bad_request, _} = err} -> {:error, err}
      {:error, reason} when is_binary(reason) -> {:error, {:bad_request, reason}}
    end
  end

  defp dispatch_action("reset", instance, _raw_args, _opts) do
    target =
      if is_binary(instance.active_session_id) do
        rehydrate_active_chat_params(WorkspaceLayout.default(), instance)
      else
        WorkspaceLayout.empty_workbench()
      end

    commit_layout_transition(instance, target)
  end

  defp dispatch_action(_other, instance, raw_args, _opts) do
    case WorkspaceLayout.apply_action(instance.layout, raw_args) do
      {:ok, next_layout} ->
        hydrated = rehydrate_active_chat_params(next_layout, instance)
        commit_layout_transition(instance, hydrated)

      {:error, reason} ->
        {:error, {:bad_request, reason}}
    end
  end

  defp commit_layout_transition(instance, next_layout) do
    {next_sid, next_cid} = recompute_active_session(instance, next_layout)

    changed? =
      next_layout != instance.layout or
        next_sid != instance.active_session_id or
        next_cid != instance.active_conversation_id

    if changed? do
      {:ok,
       %{
         instance
         | seq: instance.seq + 1,
           active_session_id: next_sid,
           active_conversation_id: next_cid,
           layout: next_layout,
           persisted?: true,
           updated_at: System.system_time(:millisecond)
       }, true}
    else
      {:ok, instance, false}
    end
  end

  # Session binding & active context resolution

  defp base_layout_for_session_bind(instance, data_dir) do
    cond do
      not instance.persisted? and instance.layout["preset_id"] == "empty-workbench" ->
        WorkspacePresets.initial_layout(data_dir: data_dir)

      instance.layout["preset_id"] == "empty-workbench" and
        is_nil(instance.active_session_id) and
          Map.keys(instance.layout["panes"] || %{}) |> Enum.sort() == ["inbox", "workspaces"] ->
        WorkspacePresets.initial_layout(data_dir: data_dir)

      true ->
        instance.layout
    end
  end

  defp ensure_session_chat_pane(layout, instance, sid, cid, preserve_settings?) do
    panes = layout["panes"] || %{}
    active_id = layout["active_pane_id"]
    active_kind = if is_binary(active_id), do: get_in(panes, [active_id, "kind"])
    focus? = not (preserve_settings? and active_kind in @preserved_entry_pane_kinds)

    case find_matching_chat_pane(panes, instance, sid, cid) do
      {:exact, pane_id} ->
        update_and_maybe_focus_chat(layout, pane_id, sid, cid, focus?)

      {:retarget, pane_id} ->
        update_and_maybe_focus_chat(layout, pane_id, sid, cid, focus?)

      :none ->
        open_fresh_chat_pane(layout, sid, cid, focus?)
    end
  end

  defp find_matching_chat_pane(panes, instance, sid, cid) do
    exact_id =
      Enum.find_value(panes, fn
        {id, %{"kind" => "chat"} = pane} ->
          case chat_pane_target(pane, instance) do
            {^sid, ^cid} -> id
            _ -> nil
          end

        _ ->
          nil
      end)

    same_sid_id =
      if is_nil(exact_id) do
        Enum.find_value(panes, fn
          {id, %{"kind" => "chat"} = pane} ->
            case chat_pane_target(pane, instance) do
              {^sid, _other_cid} -> id
              _ -> nil
            end

          _ ->
            nil
        end)
      end

    cond do
      is_binary(exact_id) ->
        {:exact, exact_id}

      is_binary(same_sid_id) ->
        {:retarget, same_sid_id}

      Map.has_key?(panes, "chat") and get_in(panes, ["chat", "kind"]) == "chat" ->
        {:retarget, "chat"}

      true ->
        :none
    end
  end

  defp update_and_maybe_focus_chat(layout, pane_id, sid, cid, focus?) do
    update_args = %{
      "action" => "update_pane_params",
      "pane_id" => pane_id,
      "params" => %{"session_id" => sid, "conversation_id" => cid}
    }

    with {:ok, updated} <- WorkspaceLayout.apply_action(layout, update_args) do
      if focus? do
        case WorkspaceLayout.apply_action(updated, %{
               "action" => "focus_pane",
               "pane_id" => pane_id
             }) do
          {:ok, focused} -> {:ok, preserve_preset_id(focused, layout["preset_id"])}
          {:error, reason} -> {:error, {:bad_request, reason}}
        end
      else
        {:ok, preserve_preset_id(updated, layout["preset_id"])}
      end
    else
      {:error, reason} -> {:error, {:bad_request, reason}}
    end
  end

  defp open_fresh_chat_pane(layout, sid, cid, focus?) do
    has_any_chat? =
      layout["panes"]
      |> Kernel.||(%{})
      |> Enum.any?(fn {_id, pane} -> pane["kind"] == "chat" end)

    open_args =
      %{
        "action" => "open_pane",
        "kind" => "chat",
        "position" => if(has_any_chat?, do: "tab", else: "left"),
        "ratio" => 0.72,
        "focus" => focus?,
        "params" => %{"session_id" => sid, "conversation_id" => cid}
      }
      |> maybe_put_primary_chat_id(
        not has_any_chat? and not Map.has_key?(layout["panes"], "chat")
      )

    case WorkspaceLayout.apply_action(layout, open_args) do
      {:ok, next} -> {:ok, next}
      {:error, reason} -> {:error, {:bad_request, reason}}
    end
  end

  defp maybe_put_primary_chat_id(args, true), do: Map.put(args, "pane_id", "chat")
  defp maybe_put_primary_chat_id(args, false), do: args

  defp preserve_preset_id(layout, nil), do: layout
  defp preserve_preset_id(layout, preset_id), do: Map.put(layout, "preset_id", preset_id)

  defp rehydrate_active_chat_params(layout, %{
         active_session_id: sid,
         active_conversation_id: cid
       })
       when is_binary(sid) and sid != "" do
    resolved_cid = normalize_cid(cid, "1")

    case get_in(layout, ["panes", "chat"]) do
      %{"kind" => "chat", "params" => params} = chat_pane ->
        if is_nil(non_empty(params["session_id"])) do
          next_params =
            Map.merge(params, %{"session_id" => sid, "conversation_id" => resolved_cid})

          put_in(layout, ["panes", "chat"], %{chat_pane | "params" => next_params})
        else
          layout
        end

      _ ->
        layout
    end
  end

  defp rehydrate_active_chat_params(layout, _instance), do: layout

  defp recompute_active_session(prev_instance, next_layout) do
    panes = next_layout["panes"] || %{}
    active_id = next_layout["active_pane_id"]
    active_pane = if is_binary(active_id), do: Map.get(panes, active_id)

    chat_targets = collect_open_chat_targets(next_layout, prev_instance)

    cond do
      chat_targets == [] ->
        {nil, nil}

      match?(%{"kind" => "chat"}, active_pane) ->
        case chat_pane_target(active_pane, prev_instance) do
          {sid, cid} when is_binary(sid) -> {sid, cid}
          _ -> hd(chat_targets)
        end

      is_binary(prev_instance.active_session_id) ->
        prev_sid = prev_instance.active_session_id
        prev_cid = prev_instance.active_conversation_id || "1"

        cond do
          {prev_sid, prev_cid} in chat_targets ->
            {prev_sid, prev_cid}

          match = Enum.find(chat_targets, fn {sid, _cid} -> sid == prev_sid end) ->
            match

          true ->
            hd(chat_targets)
        end

      true ->
        hd(chat_targets)
    end
  end

  defp collect_open_chat_targets(layout, prev_instance) do
    panes = layout["panes"] || %{}
    tiled_active = H.WorkspaceLayout.Tree.active_tiled_pane_ids(layout["root"])
    tiled_all = H.WorkspaceLayout.Tree.tiled_pane_ids(layout["root"])
    floating = Enum.map(layout["floating"] || [], & &1["pane_id"])
    ordered_ids = Enum.uniq(tiled_active ++ floating ++ tiled_all ++ Map.keys(panes))

    Enum.flat_map(ordered_ids, fn id ->
      case Map.get(panes, id) do
        %{"kind" => "chat"} = pane ->
          case chat_pane_target(pane, prev_instance) do
            {sid, cid} when is_binary(sid) -> [{sid, cid}]
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  defp has_chat_pane_for_session?(layout, instance, session_id) do
    layout["panes"]
    |> Kernel.||(%{})
    |> Enum.any?(fn
      {_id, %{"kind" => "chat"} = pane} ->
        match?({^session_id, _}, chat_pane_target(pane, instance))

      _ ->
        false
    end)
  end

  defp chat_pane_target(%{"kind" => "chat"} = pane, prev_instance) do
    params = pane["params"] || %{}

    sid =
      non_empty(params["session_id"]) ||
        if(pane["id"] == "chat", do: prev_instance.active_session_id)

    if is_binary(sid) do
      fallback_cid =
        if sid == prev_instance.active_session_id,
          do: prev_instance.active_conversation_id || "1",
          else: "1"

      {sid, normalize_cid(params["conversation_id"], fallback_cid)}
    else
      {nil, nil}
    end
  end

  defp close_all_chat_panes(layout) do
    chat_ids =
      layout["panes"]
      |> Kernel.||(%{})
      |> Enum.filter(fn {_id, pane} -> pane["kind"] == "chat" end)
      |> Enum.map(&elem(&1, 0))

    Enum.reduce(chat_ids, layout, fn id, acc ->
      case WorkspaceLayout.apply_action(acc, %{"action" => "close_pane", "pane_id" => id}) do
        {:ok, next} -> next
        {:error, _} -> acc
      end
    end)
  end

  # Persistence & validation helpers

  defp build_initial_default(data_dir, %{} = migrated_layout, now) do
    instance = %{
      id: "default",
      seq: 1,
      active_session_id: nil,
      active_conversation_id: nil,
      layout: migrated_layout,
      persisted?: true,
      updated_at: now
    }

    _ = persist_default(data_dir, instance)
    instance
  end

  defp build_initial_default(_data_dir, _nil_migrated, now) do
    %{
      id: "default",
      seq: 1,
      active_session_id: nil,
      active_conversation_id: nil,
      layout: WorkspaceLayout.empty_workbench(),
      persisted?: false,
      updated_at: now
    }
  end

  defp read_persisted(nil), do: :missing

  defp read_persisted(data_dir) when is_binary(data_dir) do
    path = Path.join(data_dir, @filename)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.stat(path),
         {:ok, bin} <- File.read(path),
         {:ok, raw} <- JSON.decode(bin),
         {:ok, parsed} <- validate_persisted_map(raw),
         {:ok, layout} <- WorkspaceLayout.validate(parsed.layout) do
      instance = %{
        id: "default",
        seq: max(1, parsed.seq),
        active_session_id: non_empty(parsed.active_session_id),
        active_conversation_id:
          if(non_empty(parsed.active_session_id),
            do: normalize_cid(parsed.active_conversation_id, "1")
          ),
        layout: layout,
        persisted?: true,
        updated_at: parsed.updated_at
      }

      {sid, cid} = recompute_active_session(instance, layout)
      {:ok, %{instance | active_session_id: sid, active_conversation_id: cid}}
    else
      _ -> :missing
    end
  end

  defp validate_persisted_map(raw) when is_map(raw) do
    Schema.validate_map(raw, [
      {:version, {:literal, @version}, default: @version},
      {:seq, {:int, min: 0}, default: 1},
      {:active_session_id, :string, nullable: true, default: nil},
      {:active_conversation_id, :string, nullable: true, default: nil},
      {:layout, :map, required: true},
      {:updated_at, :int, default: 0}
    ])
  end

  defp validate_persisted_map(_), do: {:error, "invalid workbench store"}

  defp validate_apply_preset_args(raw_args) do
    case Schema.validate_map(raw_args, [
           {:action, {:literal, "apply_preset"}, required: true},
           {:preset_id,
            {:string,
             pattern: @preset_id_regex, pattern_message: "must be a valid preset identifier"},
            required: true}
         ]) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, reason} -> {:error, {:bad_request, reason}}
    end
  end

  defp normalize_cid(val, _fallback) when is_integer(val) and val > 0,
    do: Integer.to_string(val)

  defp normalize_cid(val, fallback) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> Integer.to_string(n)
      _ -> fallback
    end
  end

  defp normalize_cid(_val, fallback), do: fallback

  defp non_empty(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty(_), do: nil

  defp write_and_sync(fd, iodata) do
    with :ok <- :file.write(fd, iodata) do
      :file.sync(fd)
    end
  end
end
