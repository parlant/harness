defmodule HWeb.Backend.HTTP.Wire do
  @moduledoc """
  Pure query builders and JSON wire decoders normalizing `H.HTTP.Router`
  responses into the same shapes as `HWeb.Backend.InVM` without creating atoms
  from external input.
  """

  alias H.Schema
  alias HWeb.CatalogState

  @harness_specs [
    {:id, default: nil},
    {:name, default: nil},
    {:description, default: nil},
    {:aliases, omit_nil: true, cast: :list_or_nil}
  ]

  @environment_specs [
    {:id, default: nil},
    {:kind, default: nil},
    {:label, default: nil},
    {:default_cwd, default: nil}
  ]

  @file_entry_specs [
    {:path, omit_nil: true},
    {:type, omit_nil: true},
    {:name, omit_nil: true},
    {:size, omit_nil: true}
  ]

  @task_specs [
    {:id, default: "", cast: :string},
    {:kind, default: nil},
    {:version, default: nil},
    {:status, default: nil},
    {:owner, default: nil},
    {:restarts, default: 0, nil_as_default: true},
    {:cancelled, default: false, cast: :boolean},
    {:abort_reason, default: nil},
    {:wake, default: nil},
    {:outcome, default: nil},
    {:created_at, default: nil},
    {:updated_at, default: nil}
  ]

  @tree_node_specs [
    {:id, default: "", cast: :string},
    {:parent_id, default: nil, cast: :optional_string},
    {:conversation_id, default: "", cast: :string},
    {:kind, default: nil},
    {:preview, default: nil},
    {:has_text, default: false, cast: :boolean},
    {:tool_name, default: nil},
    {:aborted, default: false, cast: :boolean},
    {:is_error, default: false, cast: :boolean},
    {:error, default: false, cast: :boolean},
    {:created_at, default: nil}
  ]

  @entry_specs [
    {:id, default: "", cast: :string},
    {:conversation_id, default: "", cast: :string},
    {:seq, default: nil},
    {:kind, default: nil},
    {:data, default: nil},
    {:created_at, default: nil}
  ]

  @receipt_specs [
    :version,
    :request_id,
    :seq,
    :conversation_id,
    :submission_id,
    :signal_id,
    :topic,
    :status,
    :consumed_by_task_id,
    :withdrawn,
    :title,
    {:reason, omit_nil: true},
    :aborted_conversations,
    :seeded
  ]

  @review_git_entry_specs [
    {:path, default: nil},
    {:staged, omit_nil: true},
    {:working, omit_nil: true},
    {:untracked, omit_nil: true},
    {:status, omit_nil: true}
  ]

  @api_key_profile_specs [
    {:provider, default: nil},
    {:active, default: nil},
    {:sources, default: [], nil_as_default: true}
  ]

  @key_mutation_specs [:provider, :active, :removed]

  @login_flow_specs [
    {:operation, omit_nil: true},
    {:source, omit_nil: true},
    {:state, omit_nil: true},
    {:expires_in_ms, omit_nil: true},
    {:poll_after_ms, omit_nil: true},
    {:verification_url, omit_nil: true},
    {:user_code, omit_nil: true},
    {:reason, omit_nil: true}
  ]

  @doc "Extracts non-empty `allowed_keys` from `params` into a string-keyed query map."
  @spec compact_query(map(), [atom()]) :: map()
  def compact_query(params, allowed_keys) when is_map(params) do
    Enum.reduce(allowed_keys, %{}, fn key, acc ->
      val = Schema.get_field(params, key)

      if is_nil(val) or val == "",
        do: acc,
        else: Map.put(acc, Atom.to_string(key), to_string(val))
    end)
  end

  @doc "Builds query parameters for `/api/v1/sessions/:id/review`."
  @spec build_review_query(map()) :: map()
  def build_review_query(params) when is_map(params) do
    history = Schema.get_field(params, :history)
    commit = Schema.get_field(params, :commit)
    dir = Schema.get_field(params, :dir)
    page = Schema.get_field(params, :page)

    cond do
      not is_nil(history) ->
        %{"history" => to_string(history)}

      not is_nil(commit) and is_nil(dir) and is_nil(page) ->
        %{"commit" => to_string(commit)}

      true ->
        changes =
          Schema.get_field(params, :changes, nil,
            from: ["changes?", :changes?, "changes", :changes]
          )

        %{}
        |> maybe_put_query("dir", dir)
        |> maybe_put_query("page", page)
        |> maybe_put_query("commit", commit)
        |> maybe_put_query("changes", if(not is_nil(changes), do: to_string(changes)))
    end
  end

  @doc "Builds query parameters for `/api/v1/sessions/:id/review/file`."
  @spec build_review_file_query(String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, :invalid_offset}
  def build_review_file_query(path, source, opts) do
    base = %{"path" => path, "source" => to_string(source)}

    case Keyword.fetch(opts, :offset) do
      :error -> {:ok, base}
      {:ok, offset} when is_integer(offset) -> {:ok, Map.put(base, "offset", to_string(offset))}
      {:ok, _} -> {:error, :invalid_offset}
    end
  end

  @doc "Validates and normalizes a single NDJSON workspace browse stream frame."
  @spec workspace_frame(term()) :: {:ok, map()} | :error
  def workspace_frame(%{"type" => "opened", "env_id" => env_id, "path" => path} = frame)
      when is_binary(env_id) and is_binary(path) do
    {:ok, %{type: "opened", env_id: env_id, path: path, parent_path: frame["parent_path"]}}
  end

  def workspace_frame(%{"type" => "directories", "directories" => dirs}) when is_list(dirs) do
    if Enum.all?(
         dirs,
         &match?(%{"path" => p, "name" => n} when is_binary(p) and is_binary(n), &1)
       ) do
      {:ok, %{type: "directories", directories: Enum.map(dirs, &normalize_directory/1)}}
    else
      :error
    end
  end

  def workspace_frame(%{"type" => "waiting"}), do: {:ok, %{type: "waiting"}}

  def workspace_frame(%{"type" => "done", "partial" => partial}) when is_boolean(partial),
    do: {:ok, %{type: "done", partial: partial}}

  def workspace_frame(%{"type" => "error", "code" => code}) when is_binary(code),
    do: {:ok, %{type: "error", code: code}}

  def workspace_frame(_), do: :error

  @doc "Normalizes an execution environment summary."
  @spec normalize_environment(map()) :: map()
  def normalize_environment(env) when is_map(env),
    do: Schema.extract_fields(env, @environment_specs)

  @doc "Normalizes a harness profile summary."
  @spec normalize_harness(map()) :: map()
  def normalize_harness(h) when is_map(h),
    do: Schema.extract_fields(h, @harness_specs)

  @doc "Normalizes a `/api/v1/fs` workspace browse response."
  @spec normalize_browse_workspace(map()) :: map()
  def normalize_browse_workspace(body) when is_map(body) do
    %{
      env_id: body["env_id"],
      path: body["path"],
      parent_path: Map.get(body, "parent_path", body["parent"]),
      directories: Enum.map(body["directories"] || body["entries"] || [], &normalize_directory/1),
      sessions: Enum.map(body["sessions"] || [], &CatalogState.normalize_session/1)
    }
  end

  @doc "Normalizes a file listing response."
  @spec normalize_list_files(map()) :: map()
  def normalize_list_files(body) when is_map(body) do
    %{
      env_id: body["env_id"],
      cwd: body["cwd"],
      entries: Enum.map(body["entries"] || [], &Schema.extract_fields(&1, @file_entry_specs)),
      truncated: body["truncated"] == true
    }
  end

  @doc "Normalizes a single model catalogue entry."
  @spec normalize_model(map()) :: map()
  def normalize_model(m) when is_map(m) do
    base = %{
      id: m["id"],
      provider: m["provider"],
      name: m["name"],
      context_window: m["context_window"],
      max_output_tokens: m["max_output_tokens"],
      supports_tools: m["supports_tools"] == true,
      supports_reasoning: m["supports_reasoning"] == true
    }

    base =
      if is_binary(m["provider_name"]),
        do: Map.put(base, :provider_name, m["provider_name"]),
        else: base

    base =
      if is_boolean(m["supports_images"]),
        do: Map.put(base, :supports_images, m["supports_images"]),
        else: base

    base =
      if is_map(m["price_per_million_tokens"]) do
        prices =
          for key <- [:input, :output, :cache_read, :cache_write, :reasoning],
              value = m["price_per_million_tokens"][Atom.to_string(key)],
              not is_nil(value),
              into: %{},
              do: {key, value}

        Map.put(base, :price_per_million_tokens, prices)
      else
        base
      end

    if is_binary(m["unavailable_reason"]),
      do: Map.put(base, :unavailable_reason, m["unavailable_reason"]),
      else: base
  end

  @doc "Validates and normalizes the `/api/v1/stock-models` response body."
  @spec normalize_stock_models(term()) :: {:ok, [map()]} | {:error, :invalid_response}
  def normalize_stock_models(%{"models" => models}) when is_list(models) do
    if Enum.all?(models, fn model ->
         is_map(model) and is_binary(model["id"]) and is_binary(model["provider"]) and
           is_binary(model["name"]) and is_boolean(model["supports_tools"]) and
           is_boolean(model["supports_reasoning"])
       end) do
      {:ok, Enum.map(models, &normalize_model/1)}
    else
      {:error, :invalid_response}
    end
  end

  def normalize_stock_models(_), do: {:error, :invalid_response}

  @doc "Normalizes a `/api/v1/workspaces/agents` read response."
  @spec normalize_workspace_agents(term()) :: {:ok, map()} | {:error, :invalid_response}
  def normalize_workspace_agents(%{"text" => text, "revision" => revision})
      when is_binary(text) and is_binary(revision),
      do: {:ok, %{text: text, revision: revision}}

  def normalize_workspace_agents(_), do: {:error, :invalid_response}

  @doc "Normalizes a `GET /api/v1/workspace-presets` response."
  @spec normalize_workspace_presets(term()) ::
          {:ok, %{default_preset_id: String.t(), presets: [map()]}} | {:error, :invalid_response}
  def normalize_workspace_presets(%{"default_preset_id" => default_id, "presets" => presets})
      when is_binary(default_id) and is_list(presets) do
    if Enum.all?(presets, &valid_wire_preset?/1) do
      {:ok, %{default_preset_id: default_id, presets: presets}}
    else
      {:error, :invalid_response}
    end
  end

  def normalize_workspace_presets(_), do: {:error, :invalid_response}

  @doc "Normalizes a `POST /api/v1/workspace-presets` save response."
  @spec normalize_save_workspace_preset(term()) ::
          {:ok, %{preset: map(), default_preset_id: String.t()}} | {:error, :invalid_response}
  def normalize_save_workspace_preset(%{"preset" => preset, "default_preset_id" => default_id})
      when is_binary(default_id) and is_map(preset) do
    if valid_wire_preset?(preset) do
      {:ok, %{preset: preset, default_preset_id: default_id}}
    else
      {:error, :invalid_response}
    end
  end

  def normalize_save_workspace_preset(_), do: {:error, :invalid_response}

  @doc "Normalizes a `POST /api/v1/workspace-presets/default` response."
  @spec normalize_default_workspace_preset(term()) ::
          {:ok, %{default_preset_id: String.t()}} | {:error, :invalid_response}
  def normalize_default_workspace_preset(%{"default_preset_id" => default_id})
      when is_binary(default_id),
      do: {:ok, %{default_preset_id: default_id}}

  def normalize_default_workspace_preset(_), do: {:error, :invalid_response}

  @doc "Normalizes a `POST /api/v1/workspace-presets/remove` response."
  @spec normalize_delete_workspace_preset(term()) ::
          {:ok, %{deleted_id: String.t(), default_preset_id: String.t()}}
          | {:error, :invalid_response}
  def normalize_delete_workspace_preset(%{
        "deleted_id" => deleted_id,
        "default_preset_id" => default_id
      })
      when is_binary(deleted_id) and is_binary(default_id),
      do: {:ok, %{deleted_id: deleted_id, default_preset_id: default_id}}

  def normalize_delete_workspace_preset(_), do: {:error, :invalid_response}

  @doc "Normalizes a `/api/v1/sessions/:id` session detail response."
  @spec normalize_session_detail(map()) :: map()
  def normalize_session_detail(body) when is_map(body) do
    %{
      session: CatalogState.normalize_session(body["session"]),
      conversations: Enum.map(body["conversations"] || [], &normalize_conversation/1),
      tasks: Enum.map(body["tasks"] || [], &Schema.extract_fields(&1, @task_specs))
    }
  end

  @doc "Normalizes a `/api/v1/sessions/:id/tree` session tree response."
  @spec normalize_session_tree(map()) :: map()
  def normalize_session_tree(body) when is_map(body) do
    %{
      session: CatalogState.normalize_session(body["session"]),
      conversations: Enum.map(body["conversations"] || [], &normalize_tree_conversation/1),
      nodes: Enum.map(body["nodes"] || [], &Schema.extract_fields(&1, @tree_node_specs)),
      truncated: body["truncated"] == true
    }
  end

  @doc "Normalizes a `/api/v1/sessions/:id/conversations/:cid/entries` page."
  @spec normalize_scan_entries(map()) :: map()
  def normalize_scan_entries(%{"items" => items} = body) when is_list(items) do
    %{
      items: Enum.map(items, &Schema.extract_fields(&1, @entry_specs)),
      next_cursor: body["next_cursor"]
    }
  end

  @doc "Normalizes a command or signal execution receipt."
  @spec normalize_receipt(map()) :: map()
  def normalize_receipt(r) when is_map(r), do: Schema.extract_fields(r, @receipt_specs)

  @doc "Normalizes a `/api/v1/sessions/:id/review` listing/history response."
  @spec normalize_review_browse(map()) :: map()
  def normalize_review_browse(body) when is_map(body) do
    base = %{archived: body["archived"] == true}

    base =
      if Map.has_key?(body, "commits") do
        commits =
          Enum.map(body["commits"] || [], fn c ->
            %{
              id: c["id"],
              parent: c["parent"],
              date: c["date"],
              subject: c["subject"]
            }
          end)

        Map.merge(base, %{commits: commits, next?: body["next?"] == true})
      else
        base
      end

    base =
      if is_map(body["commit"]) do
        c = body["commit"]

        Map.put(base, :commit, %{
          id: c["id"],
          parent: c["parent"],
          date: c["date"],
          subject: c["subject"],
          base: c["base"]
        })
      else
        base
      end

    base =
      if Map.has_key?(body, "entries") do
        entries =
          Enum.map(body["entries"] || [], fn e ->
            %{name: e["name"], path: e["path"], type: e["type"]}
          end)

        Map.merge(base, %{entries: entries, next?: body["next?"] == true})
      else
        base
      end

    if Map.has_key?(body, "git") do
      Map.put(base, :git, normalize_review_git(body["git"]))
    else
      base
    end
  end

  @doc "Normalizes a `/api/v1/sessions/:id/review/file` response."
  @spec normalize_review_file(term()) :: {:ok, map()} | {:error, :review_unavailable}
  def normalize_review_file(
        %{
          "kind" => "text_page",
          "text" => text,
          "offset" => offset,
          "next_offset" => next_offset
        } = body
      )
      when is_binary(text) and is_integer(offset) and offset >= 0 and
             (is_nil(next_offset) or (is_integer(next_offset) and next_offset > offset)) do
    {:ok,
     %{
       kind: :text_page,
       text: text,
       offset: offset,
       next_offset: next_offset,
       archived: body["archived"] == true
     }}
  end

  def normalize_review_file(%{"kind" => "text"} = body) do
    preview =
      case body["preview"] do
        %{"mode" => mode, "mime" => mime} ->
          mode_atom =
            case mode do
              "image" -> :image
              "html" -> :html
              "audio" -> :audio
              "video" -> :video
              _ -> nil
            end

          if mode_atom, do: {mode_atom, mime}, else: nil

        _ ->
          nil
      end

    {:ok,
     %{
       kind: :text,
       text: body["text"],
       revision: body["revision"],
       preview: preview,
       archived: body["archived"] == true
     }}
  end

  def normalize_review_file(%{"kind" => "media", "bytes" => encoded} = body)
      when is_binary(encoded) do
    mode =
      case body["mode"] do
        "image" -> :image
        "audio" -> :audio
        "video" -> :video
        _ -> nil
      end

    with {:ok, bytes} <- Base.decode64(encoded),
         true <- not is_nil(mode) do
      {:ok,
       %{
         kind: :media,
         mode: mode,
         mime: body["mime"],
         bytes: bytes,
         revision: body["revision"],
         archived: body["archived"] == true
       }}
    else
      _ -> {:error, :review_unavailable}
    end
  end

  def normalize_review_file(_), do: {:error, :review_unavailable}

  @doc "Normalizes a provider API-key profile summary."
  @spec normalize_api_key_profile(map()) :: map()
  def normalize_api_key_profile(p) when is_map(p),
    do: Schema.extract_fields(p, @api_key_profile_specs)

  @doc "Normalizes an API-key mutation receipt."
  @spec normalize_key_mutation(map()) :: map()
  def normalize_key_mutation(body) when is_map(body),
    do: Schema.extract_fields(body, @key_mutation_specs)

  @doc "Normalizes a login-capable provider summary."
  @spec normalize_login_provider(map()) :: map()
  def normalize_login_provider(p) when is_map(p) do
    sources =
      Enum.map(p["sources"] || [], fn s ->
        base = %{
          id: s["id"],
          state: s["state"],
          active: s["active"] == true
        }

        if is_binary(s["status_note"]),
          do: Map.put(base, :status_note, s["status_note"]),
          else: base
      end)

    base = %{
      id: p["id"],
      interaction: p["interaction"],
      sources: sources
    }

    base =
      if is_binary(p["status_note"]),
        do: Map.put(base, :status_note, p["status_note"]),
        else: base

    if is_boolean(p["allow_credits"]),
      do: Map.put(base, :allow_credits, p["allow_credits"]),
      else: base
  end

  @doc "Normalizes a device-login operation flow status."
  @spec normalize_login_flow(map()) :: map()
  def normalize_login_flow(f) when is_map(f),
    do: Schema.extract_fields(f, @login_flow_specs)

  defp maybe_put_query(map, _key, nil), do: map
  defp maybe_put_query(map, key, val), do: Map.put(map, key, to_string(val))

  defp valid_wire_preset?(%{"id" => id, "name" => name, "layout" => layout})
       when is_binary(id) and is_binary(name) and is_map(layout),
       do: true

  defp valid_wire_preset?(_), do: false

  defp normalize_directory(dir) do
    %{
      name: dir["name"],
      path: dir["path"],
      type: dir["type"],
      markers: dir["markers"] || [],
      direct_session_count: dir["direct_session_count"] || 0,
      subtree_session_count: dir["subtree_session_count"] || 0,
      active_session_count: dir["active_session_count"] || 0,
      latest_session:
        case dir["latest_session"] do
          nil -> nil
          sess when is_map(sess) -> CatalogState.normalize_session(sess)
        end
    }
  end

  defp normalize_conversation(c) when is_map(c) do
    %{
      id: to_string(c["id"]),
      parent: normalize_conversation_parent(c["parent"]),
      owner: c["owner"]
    }
  end

  defp normalize_tree_conversation(c) when is_map(c) do
    %{
      id: to_string(c["id"]),
      parent: normalize_conversation_parent(c["parent"]),
      owner: c["owner"],
      leaf_entry_id: c["leaf_entry_id"]
    }
  end

  defp normalize_conversation_parent(%{"conversation_id" => cid, "at" => at}),
    do: %{conversation_id: to_string(cid), at: to_string(at)}

  defp normalize_conversation_parent(_), do: nil

  defp normalize_review_git(nil), do: nil
  defp normalize_review_git("not_git"), do: :not_git
  defp normalize_review_git("git_unavailable"), do: :git_unavailable
  defp normalize_review_git("parent_unavailable"), do: :parent_unavailable

  defp normalize_review_git(%{"entries" => entries} = git) when is_list(entries) do
    %{
      entries: Enum.map(entries, &Schema.extract_fields(&1, @review_git_entry_specs)),
      truncated?: git["truncated?"] == true
    }
  end
end
