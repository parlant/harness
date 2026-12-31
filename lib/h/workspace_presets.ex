defmodule H.WorkspacePresets do
  @moduledoc """
  Built-in and user-defined reusable workspace layout presets.

  Four read-only built-in presets are always available (`"default-chat"`,
  `"chat-and-sidebar"`, `"chat-and-files"`, and `"review-workbench"`).
  User-defined presets (up to 64) and the configured default preset ID are
  persisted atomically in `<data_dir>/workspace_presets.json` with per-directory
  serialized writes.
  """

  alias H.{Schema, WorkspaceLayout}

  @presets_filename "workspace_presets.json"
  @default_preset_id "default-chat"
  @preset_id_regex ~r/\A[a-z0-9][a-z0-9._-]{0,63}\z/
  @max_user_presets 64
  @max_name_bytes 80
  @max_file_bytes 1_048_576

  @doc "Returns the list of built-in read-only workspace presets."
  @spec builtin_presets() :: [map()]
  def builtin_presets do
    [
      %{
        "id" => "default-chat",
        "name" => "Focused Chat",
        "builtin" => true,
        "layout" => WorkspaceLayout.default()
      },
      %{
        "id" => "chat-and-sidebar",
        "name" => "Chat + Details",
        "builtin" => true,
        "layout" => %{
          "version" => 1,
          "preset_id" => "chat-and-sidebar",
          "active_pane_id" => "chat",
          "panes" => %{
            "chat" => %{
              "id" => "chat",
              "kind" => "chat",
              "title" => "Chat",
              "closable" => false,
              "params" => %{}
            },
            "sidebar" => %{
              "id" => "sidebar",
              "kind" => "sidebar",
              "title" => "Details",
              "closable" => true,
              "params" => %{}
            }
          },
          "root" => %{
            "type" => "split",
            "id" => "split-1",
            "direction" => "row",
            "ratio" => 0.72,
            "first" => %{
              "type" => "pane",
              "id" => "leaf-chat",
              "pane_id" => "chat",
              "tabs" => ["chat"]
            },
            "second" => %{
              "type" => "pane",
              "id" => "leaf-sidebar",
              "pane_id" => "sidebar",
              "tabs" => ["sidebar"]
            }
          },
          "floating" => []
        }
      },
      %{
        "id" => "chat-and-files",
        "name" => "Chat + Files",
        "builtin" => true,
        "layout" => %{
          "version" => 1,
          "preset_id" => "chat-and-files",
          "active_pane_id" => "chat",
          "panes" => %{
            "files" => %{
              "id" => "files",
              "kind" => "file_browser",
              "title" => "Files",
              "closable" => true,
              "params" => %{"tab" => "files"}
            },
            "chat" => %{
              "id" => "chat",
              "kind" => "chat",
              "title" => "Chat",
              "closable" => false,
              "params" => %{}
            }
          },
          "root" => %{
            "type" => "split",
            "id" => "split-1",
            "direction" => "row",
            "ratio" => 0.24,
            "first" => %{
              "type" => "pane",
              "id" => "leaf-files",
              "pane_id" => "files",
              "tabs" => ["files"]
            },
            "second" => %{
              "type" => "pane",
              "id" => "leaf-chat",
              "pane_id" => "chat",
              "tabs" => ["chat"]
            }
          },
          "floating" => []
        }
      },
      %{
        "id" => "review-workbench",
        "name" => "Review Workbench",
        "builtin" => true,
        "layout" => %{
          "version" => 1,
          "preset_id" => "review-workbench",
          "active_pane_id" => "chat",
          "panes" => %{
            "files" => %{
              "id" => "files",
              "kind" => "file_browser",
              "title" => "Files",
              "closable" => true,
              "params" => %{"tab" => "files"}
            },
            "chat" => %{
              "id" => "chat",
              "kind" => "chat",
              "title" => "Chat",
              "closable" => false,
              "params" => %{}
            },
            "preview" => %{
              "id" => "preview",
              "kind" => "file_preview",
              "title" => "Preview",
              "closable" => true,
              "params" => %{}
            }
          },
          "root" => %{
            "type" => "split",
            "id" => "split-1",
            "direction" => "row",
            "ratio" => 0.22,
            "first" => %{
              "type" => "pane",
              "id" => "leaf-files",
              "pane_id" => "files",
              "tabs" => ["files"]
            },
            "second" => %{
              "type" => "split",
              "id" => "split-2",
              "direction" => "row",
              "ratio" => 0.52,
              "first" => %{
                "type" => "pane",
                "id" => "leaf-chat",
                "pane_id" => "chat",
                "tabs" => ["chat"]
              },
              "second" => %{
                "type" => "pane",
                "id" => "leaf-preview",
                "pane_id" => "preview",
                "tabs" => ["preview"]
              }
            }
          },
          "floating" => []
        }
      }
    ]
  end

  @doc "Lists all built-in and user-defined workspace presets plus the active default preset ID."
  @spec list_presets(keyword()) :: {:ok, %{default_preset_id: String.t(), presets: [map()]}}
  def list_presets(opts \\ []) when is_list(opts) do
    builtins = builtin_presets()
    builtin_ids = MapSet.new(builtins, & &1["id"])
    store = read_store(resolve_data_dir(opts), builtin_ids)

    user_list =
      store.presets
      |> Map.values()
      |> Enum.sort_by(&{String.downcase(&1["name"]), &1["id"]})

    all = builtins ++ user_list
    default_id = effective_default_id(store.default_preset_id, all)

    {:ok, %{default_preset_id: default_id, presets: all}}
  end

  @doc "Fetches a single workspace preset by ID."
  @spec get_preset(term(), keyword()) ::
          {:ok, map()} | {:error, :not_found | {:bad_request, String.t()}}
  def get_preset(preset_id, opts \\ []) when is_list(opts) do
    with {:ok, id} <- validate_preset_id(preset_id),
         {:ok, %{presets: presets}} <- list_presets(opts) do
      case Enum.find(presets, &(&1["id"] == id)) do
        nil -> {:error, :not_found}
        preset -> {:ok, preset}
      end
    end
  end

  @doc """
  Creates or updates a user-defined workspace preset in `<data_dir>/workspace_presets.json`.

  Accepts `name` (required), optional `id` (slugified from `name` when omitted),
  `layout` (required; sanitized via `H.WorkspaceLayout.to_preset_template/1`),
  and optional `set_default` (`boolean()`).
  """
  @spec save_preset(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def save_preset(params, opts \\ [])

  def save_preset(params, opts) when is_map(params) and is_list(opts) do
    with {:ok, data_dir} <- require_data_dir(opts),
         {:ok, parsed} <- validate_save_params(params) do
      with_dir_lock(data_dir, fn ->
        builtin_ids = builtin_id_set()

        if MapSet.member?(builtin_ids, parsed.id) do
          {:error, {:conflict, "cannot overwrite built-in preset"}}
        else
          store = read_store(data_dir, builtin_ids)

          if not Map.has_key?(store.presets, parsed.id) and
               map_size(store.presets) >= @max_user_presets do
            {:error, {:bad_request, "maximum user preset limit (#{@max_user_presets}) reached"}}
          else
            now = System.system_time(:millisecond)

            preset = %{
              "id" => parsed.id,
              "name" => parsed.name,
              "builtin" => false,
              "layout" => Map.put(parsed.template, "preset_id", parsed.id),
              "updated_at" => now
            }

            next_presets = Map.put(store.presets, parsed.id, preset)

            next_default =
              if parsed.set_default do
                parsed.id
              else
                effective_default_id(
                  store.default_preset_id,
                  builtin_presets() ++ Map.values(next_presets)
                )
              end

            next_store = %{default_preset_id: next_default, presets: next_presets}

            with :ok <- write_store(data_dir, next_store) do
              {:ok, %{preset: preset, default_preset_id: next_default}}
            end
          end
        end
      end)
    end
  end

  def save_preset(_params, _opts), do: {:error, {:bad_request, "expected a map"}}

  @doc "Deletes a user-defined workspace preset by ID."
  @spec delete_preset(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_preset(preset_id, opts \\ []) when is_list(opts) do
    with {:ok, data_dir} <- require_data_dir(opts),
         {:ok, id} <- validate_preset_id(preset_id) do
      with_dir_lock(data_dir, fn ->
        builtin_ids = builtin_id_set()

        if MapSet.member?(builtin_ids, id) do
          {:error, {:conflict, "cannot delete built-in preset"}}
        else
          store = read_store(data_dir, builtin_ids)

          if Map.has_key?(store.presets, id) do
            next_presets = Map.delete(store.presets, id)

            next_default =
              if store.default_preset_id == id do
                @default_preset_id
              else
                effective_default_id(
                  store.default_preset_id,
                  builtin_presets() ++ Map.values(next_presets)
                )
              end

            with :ok <-
                   write_store(data_dir, %{
                     default_preset_id: next_default,
                     presets: next_presets
                   }) do
              {:ok, %{deleted_id: id, default_preset_id: next_default}}
            end
          else
            {:error, :not_found}
          end
        end
      end)
    end
  end

  @doc "Sets the default preset ID used when initializing new sessions."
  @spec set_default_preset(term(), keyword()) :: {:ok, map()} | {:error, term()}
  def set_default_preset(preset_id, opts \\ []) when is_list(opts) do
    with {:ok, data_dir} <- require_data_dir(opts),
         {:ok, id} <- validate_preset_id(preset_id) do
      with_dir_lock(data_dir, fn ->
        builtin_ids = builtin_id_set()
        store = read_store(data_dir, builtin_ids)

        if MapSet.member?(builtin_ids, id) or Map.has_key?(store.presets, id) do
          with :ok <- write_store(data_dir, %{store | default_preset_id: id}) do
            {:ok, %{default_preset_id: id}}
          end
        else
          {:error, :not_found}
        end
      end)
    end
  end

  @doc """
  Resolves the initial workspace layout for a newly created session from the
  configured default preset, falling back to `H.WorkspaceLayout.default/0`.
  """
  @spec initial_layout(keyword()) :: WorkspaceLayout.t()
  def initial_layout(opts \\ []) when is_list(opts) do
    {:ok, %{default_preset_id: default_id, presets: presets}} = list_presets(opts)

    case Enum.find(presets, &(&1["id"] == default_id)) do
      %{"id" => id, "layout" => layout} ->
        case WorkspaceLayout.apply_preset(WorkspaceLayout.default(), %{
               "id" => id,
               "layout" => layout
             }) do
          {:ok, resolved} -> resolved
          {:error, _} -> WorkspaceLayout.default()
        end

      _ ->
        WorkspaceLayout.default()
    end
  end

  # Private validation & storage helpers

  defp builtin_id_set, do: MapSet.new(builtin_presets(), & &1["id"])

  defp resolve_data_dir(opts) do
    if Keyword.has_key?(opts, :data_dir) do
      Keyword.get(opts, :data_dir)
    else
      Application.get_env(:harness, :data_dir)
    end
  end

  defp require_data_dir(opts) do
    case resolve_data_dir(opts) do
      dir when is_binary(dir) and dir != "" -> {:ok, Path.expand(dir)}
      _ -> {:error, :storage_unavailable}
    end
  end

  defp validate_preset_id(id) when is_binary(id) do
    if Regex.match?(@preset_id_regex, id),
      do: {:ok, id},
      else: {:error, {:bad_request, "invalid preset_id"}}
  end

  defp validate_preset_id(_), do: {:error, {:bad_request, "preset_id must be a string"}}

  defp validate_save_params(params) do
    with {:ok, parsed} <-
           Schema.validate_map(params, [
             {:id,
              {:string,
               pattern: @preset_id_regex, pattern_message: "must be a valid preset identifier"},
              blank_as_missing: true},
             {:name, :trimmed_string, required: true},
             {:layout, :map, required: true},
             {:set_default, :boolean, default: false}
           ]),
         :ok <- validate_name(parsed.name),
         {:ok, id} <- resolve_save_id(parsed),
         {:ok, template} <- WorkspaceLayout.to_preset_template(parsed.layout) do
      {:ok, %{id: id, name: parsed.name, template: template, set_default: parsed.set_default}}
    else
      {:error, reason} when is_binary(reason) -> {:error, {:bad_request, reason}}
      {:error, _} = err -> err
    end
  end

  defp validate_name(name) do
    cond do
      not String.valid?(name) ->
        {:error, "name: must be valid UTF-8"}

      String.contains?(name, <<0>>) or Regex.match?(~r/[\x00-\x1F\x7F]/u, name) ->
        {:error, "name: must not contain control characters"}

      byte_size(name) > @max_name_bytes ->
        {:error, "name: must be at most #{@max_name_bytes} bytes"}

      true ->
        :ok
    end
  end

  defp resolve_save_id(%{id: id}) when is_binary(id), do: {:ok, id}

  defp resolve_save_id(%{name: name}) do
    slug =
      name
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "-")
      |> String.trim("-._")
      |> String.slice(0, 64)

    if Regex.match?(@preset_id_regex, slug) do
      {:ok, slug}
    else
      {:error, "name: cannot derive a valid preset id"}
    end
  end

  defp with_dir_lock(canonical_dir, fun) do
    :global.trans({__MODULE__, canonical_dir}, fun, [node()])
  end

  defp presets_path(data_dir), do: Path.join(Path.expand(data_dir), @presets_filename)

  defp read_store(nil, _builtin_ids),
    do: %{default_preset_id: @default_preset_id, presets: %{}}

  defp read_store(data_dir, builtin_ids) when is_binary(data_dir) do
    path = presets_path(data_dir)

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file_bytes <-
           File.stat(path),
         {:ok, bin} <- File.read(path),
         {:ok, decoded} when is_map(decoded) <- JSON.decode(bin) do
      parse_store(decoded, builtin_ids)
    else
      _ -> %{default_preset_id: @default_preset_id, presets: %{}}
    end
  end

  defp parse_store(%{"version" => 1} = decoded, builtin_ids) do
    raw_presets = Map.get(decoded, "presets")
    raw_default = Map.get(decoded, "default_preset_id")

    presets =
      if is_map(raw_presets) do
        Enum.reduce(raw_presets, %{}, fn {id, entry}, acc ->
          case normalize_stored_preset(id, entry, builtin_ids) do
            {:ok, preset} -> Map.put(acc, id, preset)
            :skip -> acc
          end
        end)
      else
        %{}
      end

    default_id =
      if is_binary(raw_default) and Regex.match?(@preset_id_regex, raw_default),
        do: raw_default,
        else: @default_preset_id

    %{default_preset_id: default_id, presets: presets}
  end

  defp parse_store(_decoded, _builtin_ids),
    do: %{default_preset_id: @default_preset_id, presets: %{}}

  defp normalize_stored_preset(id, entry, builtin_ids)
       when is_binary(id) and is_map(entry) do
    with true <- Regex.match?(@preset_id_regex, id),
         false <- MapSet.member?(builtin_ids, id),
         name when is_binary(name) <- Map.get(entry, "name"),
         :ok <- validate_name(String.trim(name)),
         {:ok, template} <- WorkspaceLayout.to_preset_template(Map.get(entry, "layout")) do
      {:ok,
       %{
         "id" => id,
         "name" => String.trim(name),
         "builtin" => false,
         "layout" => Map.put(template, "preset_id", id),
         "updated_at" => Map.get(entry, "updated_at")
       }}
    else
      _ -> :skip
    end
  end

  defp normalize_stored_preset(_id, _entry, _builtin_ids), do: :skip

  defp effective_default_id(candidate, all_presets) when is_binary(candidate) do
    if Enum.any?(all_presets, &(&1["id"] == candidate)),
      do: candidate,
      else: @default_preset_id
  end

  defp write_store(data_dir, %{default_preset_id: default_id, presets: presets}) do
    path = presets_path(data_dir)
    dir = Path.dirname(path)
    tmp_path = "#{path}.tmp.#{System.unique_integer([:positive, :monotonic])}"

    payload = %{
      "version" => 1,
      "default_preset_id" => default_id,
      "presets" => presets
    }

    with :ok <- File.mkdir_p(dir),
         encoded = IO.iodata_to_binary(JSON.encode_to_iodata!(payload)),
         :ok <- File.write(tmp_path, encoded),
         :ok <- File.rename(tmp_path, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp_path)
        {:error, reason}
    end
  end
end
