defmodule H.Schema do
  @moduledoc """
  Declarative boundary casting, validation, field projection, and pure-data JSON
  serialization for untrusted JSON maps, query parameters, storage records, and
  domain structs.

  Never calls `String.to_atom/1` on external input. Field specs define the exact
  permitted atom keys and types; keys are read by `Atom.to_string(key)` (or
  fallback atom key for in-VM callers) while preserving legitimate `false` and
  `nil` values.
  """

  @session_id_regex ~r/^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$/
  @pos_int_regex ~r/^[0-9]+$/
  @max_title_length 200
  @max_role_length 64
  @invalid_tag "must be 1–64 characters without commas or control characters"

  @type custom_validator :: (term() -> {:ok, term()} | {:error, String.t()})

  @type field_type ::
          :string
          | {:string, keyword()}
          | :non_empty_string
          | :trimmed_string
          | :coerced_string
          | :title
          | :role
          | :id_string
          | :session_id
          | :session_tags
          | :abs_path
          | :boolean
          | :query_bool
          | :int
          | {:int, keyword()}
          | :pos_int
          | {:pos_int, keyword()}
          | {:float, keyword()}
          | {:literal, term()}
          | {:enum, [term()]}
          | :map
          | {:map, [field_spec()]}
          | {:struct, module(), [field_spec()]}
          | {:list, field_type()}
          | {:list, field_type(), keyword()}
          | {:custom, custom_validator()}
          | :any

  @type field_spec :: {atom(), field_type()} | {atom(), field_type(), keyword()}

  @type extract_spec ::
          atom()
          | {atom(), keyword()}

  @doc """
  Validates and casts an untrusted map against `field_specs`.

  Each spec is `{field_key, type}` or `{field_key, type, opts}` where `opts`
  supports:
    * `:required` - fail with `"\#{key} is required"` when missing (default `false`)
    * `:default` - value inserted when the key is missing (or blank when `blank_as_missing: true`)
    * `:nullable` - allow explicit `nil` values (default `false`)
    * `:blank_as_nil` - treat `""` (or trimmed blank strings) as `nil` before validation
    * `:blank_as_missing` - treat `nil` or `""` as absent so `:default` / optionality applies
    * `:from` - custom source string key (or list of source keys) to probe before `key`
    * `:cast` - post-validation transform `(val -> {:ok, term()} | {:error, String.t()} | term())`

  Unknown keys in `input` are ignored and omitted from the returned atom-keyed map.
  """
  @spec validate_map(term(), [field_spec()]) :: {:ok, map()} | {:error, String.t()}
  def validate_map(input, field_specs) when is_map(input) and is_list(field_specs) do
    Enum.reduce_while(field_specs, {:ok, %{}}, fn raw_spec, {:ok, acc} ->
      {key, type, opts} = normalize_spec(raw_spec)
      spec = %{key: key, key_str: Atom.to_string(key), type: type, opts: opts}

      case fetch_spec_input(input, spec) do
        :error ->
          handle_missing(acc, spec)

        {:ok, raw_val} ->
          handle_present(acc, spec, raw_val)
      end
    end)
  end

  def validate_map(_input, _field_specs), do: {:error, "expected a map"}

  @doc """
  Validates `input` against `field_specs` and materializes `struct_mod` via `struct!/2`,
  checking `@enforce_keys` and compile-time struct field membership.
  """
  @spec cast_struct(module(), term(), [field_spec()]) :: {:ok, struct()} | {:error, String.t()}
  def cast_struct(struct_mod, input, field_specs)
      when is_atom(struct_mod) and is_list(field_specs) do
    with {:ok, attrs} <- validate_map(input, field_specs) do
      {:ok, struct!(struct_mod, attrs)}
    end
  end

  @doc """
  Fetches a single field from `map` without creating atoms, preserving `false` and `nil`.

  Options:
    * `:prefer` - `:string` (default, checks `Atom.to_string(key)` then `key`) or
      `:atom` (checks `key` then `Atom.to_string(key)`).
    * `:from` - explicit source key or list of source keys to check in order.
  """
  @spec fetch_field(map(), atom(), keyword()) :: {:ok, term()} | :error
  def fetch_field(map, key, opts \\ []) when is_map(map) and is_atom(key) and is_list(opts) do
    source = if is_struct(map), do: Map.from_struct(map), else: map

    case Keyword.fetch(opts, :from) do
      {:ok, keys} ->
        fetch_first_key(source, List.wrap(keys))

      :error ->
        key_str = Atom.to_string(key)

        case Keyword.get(opts, :prefer, :string) do
          :atom ->
            case Map.fetch(source, key) do
              {:ok, _} = found -> found
              :error -> Map.fetch(source, key_str)
            end

          :string ->
            case Map.fetch(source, key_str) do
              {:ok, _} = found -> found
              :error -> Map.fetch(source, key)
            end
        end
    end
  end

  @doc """
  Convenience wrapper around `fetch_field/3` returning `default` when absent.
  Preserves explicit `false` and `nil` values when the key is present.
  """
  @spec get_field(map(), atom(), term(), keyword()) :: term()
  def get_field(map, key, default \\ nil, opts \\ [])
      when is_map(map) and is_atom(key) and is_list(opts) do
    case fetch_field(map, key, opts) do
      {:ok, val} -> val
      :error -> default
    end
  end

  @doc """
  Tolerantly projects a fixed list of fields from an untrusted/wire/storage `map`
  into an atom-keyed map (or `into: StructModule`) without calling `String.to_atom/1`.

  Each item in `specs` may be:
    * `key` (atom) — copies `{key, value}` if present under `"key"` or `:key`
    * `{key, field_opts}` — supports:
      * `:default` - fallback value when key is absent (or `nil` when `nil_as_default: true`)
      * `:nil_as_default` - also use `:default` when the present value is `nil`
      * `:omit_nil` - omit the key from the result when the resolved value is `nil`
      * `:from` - alternative source key or list of source keys
      * `:prefer` - `:string` (default) or `:atom`
      * `:cast` - built-in cast atom (`:string`, `:optional_string`, `:boolean`,
        `:list_or_nil`) or a 1-arity transform function `(value -> term())`

  Global `opts`:
    * `:prefer` - `:string` (default) or `:atom`
    * `:into` - optional struct module to materialize via `struct!/2`
  """
  @spec extract_fields(map(), [extract_spec()], keyword()) :: map() | struct()
  def extract_fields(map, specs, opts \\ [])
      when is_map(map) and is_list(specs) and is_list(opts) do
    prefer = Keyword.get(opts, :prefer, :string)

    acc =
      Enum.reduce(specs, %{}, fn spec, acc ->
        {key, field_opts} = normalize_extract_spec(spec)
        fetch_opts = build_extract_fetch_opts(field_opts, prefer)

        case fetch_field(map, key, fetch_opts) do
          {:ok, nil} ->
            cond do
              Keyword.get(field_opts, :omit_nil, false) ->
                acc

              Keyword.get(field_opts, :nil_as_default, false) and
                  Keyword.has_key?(field_opts, :default) ->
                put_extracted(acc, key, Keyword.fetch!(field_opts, :default), field_opts)

              true ->
                put_extracted(acc, key, nil, field_opts)
            end

          {:ok, val} ->
            put_extracted(acc, key, val, field_opts)

          :error ->
            if Keyword.has_key?(field_opts, :default) do
              val = Keyword.fetch!(field_opts, :default)

              if is_nil(val) and Keyword.get(field_opts, :omit_nil, false) do
                acc
              else
                Map.put(acc, key, val)
              end
            else
              acc
            end
        end
      end)

    case Keyword.get(opts, :into) do
      nil -> acc
      struct_mod when is_atom(struct_mod) -> struct!(struct_mod, acc)
    end
  end

  @doc """
  Recursively converts structs, atom-keyed maps, and lists into JSON-ready
  string-keyed data, redacting `%H.Credentials.Redacted{}` wrappers so raw
  secrets never leak through generic struct conversion.

  Options:
    * `:omit_nil` - drop map entries whose serialized value is `nil` (default `false`)
  """
  @spec to_json_map(term(), keyword()) :: term()
  def to_json_map(value, opts \\ []) when is_list(opts) do
    omit_nil? = Keyword.get(opts, :omit_nil, false)
    encode_json_value(value, omit_nil?)
  end

  @doc """
  Validates a session ID against `^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$`
  to prevent path traversal in session directories.
  """
  @spec validate_session_id(term()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_session_id(id) when is_binary(id) do
    if Regex.match?(@session_id_regex, id) do
      {:ok, id}
    else
      {:error, "invalid session_id"}
    end
  end

  def validate_session_id(_), do: {:error, "session_id must be a string"}

  @doc """
  Parses a positive integer from either an integer (`> 0`) or a base-10 digit string.
  """
  @spec parse_pos_int(term()) :: {:ok, pos_integer()} | {:error, String.t()}
  def parse_pos_int(val) when is_integer(val) and val > 0, do: {:ok, val}

  def parse_pos_int(val) when is_binary(val) do
    if Regex.match?(@pos_int_regex, val) do
      case String.to_integer(val) do
        n when n > 0 -> {:ok, n}
        _ -> {:error, "must be a positive integer"}
      end
    else
      {:error, "must be a positive integer"}
    end
  end

  def parse_pos_int(_), do: {:error, "must be a positive integer"}

  @doc """
  Parses a strict query/parameter boolean (`true`, `false`, `"true"`, `"false"`, `"1"`, `"0"`).
  """
  @spec parse_query_bool(term()) :: {:ok, boolean()} | {:error, String.t()}
  def parse_query_bool(true), do: {:ok, true}
  def parse_query_bool("true"), do: {:ok, true}
  def parse_query_bool("1"), do: {:ok, true}
  def parse_query_bool(false), do: {:ok, false}
  def parse_query_bool("false"), do: {:ok, false}
  def parse_query_bool("0"), do: {:ok, false}
  def parse_query_bool(_), do: {:error, "must be a boolean"}

  @doc """
  Normalizes a session title: converts `nil` or blank strings to `nil`,
  collapses CR/LF/tabs to spaces, trims whitespace, and rejects NUL bytes,
  control characters, or titles exceeding #{@max_title_length} characters.
  """
  @spec normalize_title(term()) :: {:ok, nil | String.t()} | {:error, String.t()}
  def normalize_title(nil), do: {:ok, nil}

  def normalize_title(value) when is_binary(value) do
    if String.contains?(value, <<0>>) do
      {:error, "must not contain NUL bytes"}
    else
      cleaned =
        value
        |> String.replace(~r/[\r\n\t]+/, " ")
        |> String.trim()

      cond do
        cleaned == "" ->
          {:ok, nil}

        Regex.match?(~r/[\x00-\x1F\x7F]/u, cleaned) ->
          {:error, "must not contain control characters"}

        String.length(cleaned) > @max_title_length ->
          {:error, "must be at most #{@max_title_length} characters"}

        true ->
          {:ok, cleaned}
      end
    end
  end

  def normalize_title(_), do: {:error, "must be a string"}

  @doc """
  Normalizes an optional session role label: converts `nil` or blank strings to `nil`,
  trims whitespace, and rejects control characters or roles exceeding #{@max_role_length} characters.
  """
  @spec normalize_role(term()) :: {:ok, nil | String.t()} | {:error, String.t()}
  def normalize_role(nil), do: {:ok, nil}

  def normalize_role(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        {:ok, nil}

      String.contains?(value, <<0>>) or Regex.match?(~r/[\x00-\x1F\x7F]/u, value) ->
        {:error, "must not contain control characters"}

      String.length(trimmed) > @max_role_length ->
        {:error, "must be at most #{@max_role_length} characters"}

      true ->
        {:ok, trimmed}
    end
  end

  def normalize_role(_), do: {:error, "must be a string"}

  # Internal validation helpers

  defp normalize_spec({key, type}) when is_atom(key), do: {key, type, []}

  defp normalize_spec({key, type, opts}) when is_atom(key) and is_list(opts),
    do: {key, type, opts}

  defp normalize_extract_spec(key) when is_atom(key), do: {key, []}

  defp normalize_extract_spec({key, opts}) when is_atom(key) and is_list(opts),
    do: {key, opts}

  defp build_extract_fetch_opts(field_opts, default_prefer) do
    prefer = Keyword.get(field_opts, :prefer, default_prefer)

    case Keyword.fetch(field_opts, :from) do
      {:ok, from} -> [from: from, prefer: prefer]
      :error -> [prefer: prefer]
    end
  end

  defp put_extracted(acc, key, val, field_opts) do
    transformed = apply_extract_cast(val, Keyword.get(field_opts, :cast))

    if is_nil(transformed) and Keyword.get(field_opts, :omit_nil, false) do
      acc
    else
      Map.put(acc, key, transformed)
    end
  end

  defp apply_extract_cast(val, nil), do: val
  defp apply_extract_cast(val, :string), do: to_string(val)
  defp apply_extract_cast(nil, :optional_string), do: nil
  defp apply_extract_cast(val, :optional_string), do: to_string(val)
  defp apply_extract_cast(val, :boolean), do: val == true
  defp apply_extract_cast(val, :list_or_nil) when is_list(val), do: val
  defp apply_extract_cast(_val, :list_or_nil), do: nil
  defp apply_extract_cast(val, fun) when is_function(fun, 1), do: fun.(val)

  defp fetch_spec_input(input, %{key: key, key_str: key_str, opts: opts}) do
    case Keyword.fetch(opts, :from) do
      {:ok, keys} ->
        fetch_first_key(input, List.wrap(keys))

      :error ->
        case Map.fetch(input, key_str) do
          {:ok, _} = found -> found
          :error -> Map.fetch(input, key)
        end
    end
  end

  defp fetch_first_key(_map, []), do: :error

  defp fetch_first_key(map, [k | rest]) do
    case Map.fetch(map, k) do
      {:ok, _} = found ->
        found

      :error ->
        alt =
          cond do
            is_atom(k) -> Map.fetch(map, Atom.to_string(k))
            true -> :error
          end

        case alt do
          {:ok, _} = found -> found
          :error -> fetch_first_key(map, rest)
        end
    end
  end

  defp handle_present(acc, %{opts: opts} = spec, raw_val) do
    cond do
      Keyword.get(opts, :blank_as_missing, false) and raw_val in [nil, ""] ->
        handle_missing(acc, spec)

      Keyword.get(opts, :blank_as_nil, false) and is_binary(raw_val) and
          String.trim(raw_val) == "" ->
        next_spec = %{spec | opts: Keyword.put(opts, :blank_as_nil, false)}
        handle_present(acc, next_spec, nil)

      is_nil(raw_val) and Keyword.get(opts, :nullable, false) ->
        apply_post_cast(acc, spec, nil)

      true ->
        validate_and_put(acc, spec, raw_val)
    end
  end

  defp handle_missing(acc, %{key: key, key_str: key_str, opts: opts}) do
    cond do
      Keyword.has_key?(opts, :default) ->
        {:cont, {:ok, Map.put(acc, key, Keyword.fetch!(opts, :default))}}

      Keyword.get(opts, :required, false) ->
        {:halt, {:error, "#{key_str} is required"}}

      true ->
        {:cont, {:ok, acc}}
    end
  end

  defp validate_and_put(acc, %{key_str: key_str, type: type} = spec, value) do
    case validate_value(type, value) do
      {:ok, validated} -> apply_post_cast(acc, spec, validated)
      {:error, reason} -> {:halt, {:error, "#{key_str}: #{reason}"}}
    end
  end

  defp apply_post_cast(acc, %{key: key, key_str: key_str, opts: opts}, value) do
    case Keyword.get(opts, :cast) do
      nil ->
        {:cont, {:ok, Map.put(acc, key, value)}}

      fun when is_function(fun, 1) ->
        case fun.(value) do
          {:ok, next_val} -> {:cont, {:ok, Map.put(acc, key, next_val)}}
          {:error, reason} -> {:halt, {:error, "#{key_str}: #{reason}"}}
          next_val -> {:cont, {:ok, Map.put(acc, key, next_val)}}
        end
    end
  end

  defp validate_value(:string, value) when is_binary(value), do: {:ok, value}
  defp validate_value(:string, _), do: {:error, "must be a string"}

  defp validate_value({:string, opts}, value) when is_binary(value) and is_list(opts) do
    min_bytes = Keyword.get(opts, :min_bytes)
    max_bytes = Keyword.get(opts, :max_bytes)
    min_len = Keyword.get(opts, :min_length)
    max_len = Keyword.get(opts, :max_length)
    no_nul? = Keyword.get(opts, :no_nul, false)
    pattern = Keyword.get(opts, :pattern)

    cond do
      not String.valid?(value) ->
        {:error, "must be valid UTF-8"}

      no_nul? and String.contains?(value, <<0>>) ->
        {:error, "must not contain NUL bytes"}

      not is_nil(min_bytes) and byte_size(value) < min_bytes ->
        {:error, "must be at least #{min_bytes} bytes"}

      not is_nil(max_bytes) and byte_size(value) > max_bytes ->
        {:error, "must be at most #{max_bytes} bytes"}

      not is_nil(min_len) and String.length(value) < min_len ->
        {:error, "must be at least #{min_len} characters"}

      not is_nil(max_len) and String.length(value) > max_len ->
        {:error, "must be at most #{max_len} characters"}

      not is_nil(pattern) and not Regex.match?(pattern, value) ->
        {:error, Keyword.get(opts, :pattern_message, "has invalid format")}

      true ->
        {:ok, value}
    end
  end

  defp validate_value({:string, _opts}, _), do: {:error, "must be a string"}

  defp validate_value(:non_empty_string, value) when is_binary(value) do
    if byte_size(String.trim(value)) > 0 do
      {:ok, value}
    else
      {:error, "must be a non-empty string"}
    end
  end

  defp validate_value(:non_empty_string, _), do: {:error, "must be a non-empty string"}

  defp validate_value(:trimmed_string, value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:error, "must be a non-empty string"}
      trimmed -> {:ok, trimmed}
    end
  end

  defp validate_value(:trimmed_string, _), do: {:error, "must be a non-empty string"}

  defp validate_value(:coerced_string, value) when is_binary(value), do: {:ok, value}

  defp validate_value(:coerced_string, value) when is_integer(value),
    do: {:ok, Integer.to_string(value)}

  defp validate_value(:coerced_string, value) when is_atom(value) and not is_nil(value),
    do: {:ok, Atom.to_string(value)}

  defp validate_value(:coerced_string, _), do: {:error, "must be a string or integer"}

  defp validate_value(:title, value), do: normalize_title(value)
  defp validate_value(:role, value), do: normalize_role(value)

  defp validate_value(:id_string, value) when is_binary(value) do
    if Regex.match?(@session_id_regex, value) do
      {:ok, value}
    else
      {:error, "must be a valid id string"}
    end
  end

  defp validate_value(:id_string, _), do: {:error, "must be a valid id string"}

  defp validate_value(:session_id, value), do: validate_session_id(value)

  defp validate_value(:session_tags, tags) when is_list(tags) do
    if length(tags) <= 32 do
      case validate_value({:list, :session_tag}, tags) do
        {:ok, validated} -> {:ok, Enum.uniq(validated)}
        error -> error
      end
    else
      {:error, "must contain at most 32 tags"}
    end
  end

  defp validate_value(:session_tags, _), do: {:error, "must be a list of tags"}

  defp validate_value(:session_tag, tag) when is_binary(tag) and byte_size(tag) <= 256 do
    with true <- String.valid?(tag),
         false <- Regex.match?(~r/[,\p{Cc}]/u, tag),
         trimmed when trimmed != "" <- String.trim(tag),
         true <- String.length(trimmed) <= 64 do
      {:ok, trimmed}
    else
      _ -> {:error, @invalid_tag}
    end
  end

  defp validate_value(:session_tag, _),
    do: {:error, @invalid_tag}

  defp validate_value(:abs_path, value) when is_binary(value) do
    if Path.type(value) == :absolute and not String.contains?(value, <<0>>) do
      {:ok, value}
    else
      {:error, "must be an absolute path"}
    end
  end

  defp validate_value(:abs_path, _), do: {:error, "must be an absolute path"}

  defp validate_value(:boolean, value) when is_boolean(value), do: {:ok, value}
  defp validate_value(:boolean, _), do: {:error, "must be a boolean"}

  defp validate_value(:query_bool, value), do: parse_query_bool(value)

  defp validate_value(:int, value) when is_integer(value), do: {:ok, value}
  defp validate_value(:int, _), do: {:error, "must be an integer"}

  defp validate_value({:int, opts}, value) when is_integer(value) and is_list(opts) do
    check_int_bounds(value, opts)
  end

  defp validate_value({:int, opts}, value) when is_binary(value) and is_list(opts) do
    if Keyword.get(opts, :coerce, false) and Regex.match?(~r/^-?[0-9]+$/, value) do
      check_int_bounds(String.to_integer(value), opts)
    else
      {:error, "must be an integer"}
    end
  end

  defp validate_value({:int, _opts}, _), do: {:error, "must be an integer"}

  defp validate_value(:pos_int, value), do: parse_pos_int(value)

  defp validate_value({:pos_int, opts}, value) when is_list(opts) do
    with {:ok, n} <- parse_pos_int(value) do
      check_int_bounds(n, opts)
    end
  end

  defp validate_value({:float, opts}, value) when is_number(value) and is_list(opts) do
    gt = Keyword.get(opts, :gt)
    min = Keyword.get(opts, :min)
    max = Keyword.get(opts, :max)

    cond do
      not is_nil(gt) and value <= gt -> {:error, "must be > #{gt}"}
      not is_nil(min) and value < min -> {:error, "must be >= #{min}"}
      not is_nil(max) and value > max -> {:error, "must be <= #{max}"}
      true -> {:ok, value * 1.0}
    end
  end

  defp validate_value({:float, _opts}, _), do: {:error, "must be a number"}

  defp validate_value({:literal, expected}, value) do
    if value === expected do
      {:ok, value}
    else
      {:error, "must equal #{inspect(expected)}"}
    end
  end

  defp validate_value({:enum, allowed}, value) when is_list(allowed) do
    if value in allowed do
      {:ok, value}
    else
      {:error, "must be one of #{inspect(allowed)}"}
    end
  end

  defp validate_value(:map, value) when is_map(value), do: {:ok, value}
  defp validate_value(:map, _), do: {:error, "must be a map"}

  defp validate_value({:map, specs}, value) when is_map(value) and is_list(specs) do
    validate_map(value, specs)
  end

  defp validate_value({:map, _specs}, _), do: {:error, "must be a map"}

  defp validate_value({:struct, struct_mod, specs}, value)
       when is_atom(struct_mod) and is_map(value) and is_list(specs) do
    cast_struct(struct_mod, value, specs)
  end

  defp validate_value({:struct, _struct_mod, _specs}, _), do: {:error, "must be a map"}

  defp validate_value({:list, item_type}, value), do: validate_list(item_type, value, [])

  defp validate_value({:list, item_type, opts}, value) when is_list(opts),
    do: validate_list(item_type, value, opts)

  defp validate_value({:custom, fun}, value) when is_function(fun, 1) do
    fun.(value)
  end

  defp validate_value(:any, value), do: {:ok, value}

  defp check_int_bounds(value, opts) do
    min = Keyword.get(opts, :min)
    max = Keyword.get(opts, :max)

    cond do
      not is_nil(min) and value < min -> {:error, "must be >= #{min}"}
      not is_nil(max) and value > max -> {:error, "must be <= #{max}"}
      true -> {:ok, value}
    end
  end

  defp validate_list(item_type, value, opts) when is_list(value) do
    min_len = Keyword.get(opts, :min_length)
    max_len = Keyword.get(opts, :max_length)
    uniq? = Keyword.get(opts, :uniq, false)

    cond do
      not is_nil(min_len) and length(value) < min_len ->
        if min_len == 1,
          do: {:error, "must be a non-empty list"},
          else: {:error, "must contain at least #{min_len} items"}

      not is_nil(max_len) and length(value) > max_len ->
        {:error, "must contain at most #{max_len} items"}

      true ->
        value
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {item, idx}, {:ok, acc} ->
          case validate_value(item_type, item) do
            {:ok, validated} -> {:cont, {:ok, [validated | acc]}}
            {:error, reason} -> {:halt, {:error, "item #{idx}: #{reason}"}}
          end
        end)
        |> case do
          {:ok, items} ->
            ordered = Enum.reverse(items)
            {:ok, if(uniq?, do: Enum.uniq(ordered), else: ordered)}

          err ->
            err
        end
    end
  end

  defp validate_list(_item_type, _value, _opts), do: {:error, "must be a list"}

  defp encode_json_value(%H.Credentials.Redacted{}, _omit_nil?), do: "[REDACTED]"
  defp encode_json_value(%H.Credentials.CacheEntry{}, _omit_nil?), do: "[REDACTED]"

  defp encode_json_value(val, omit_nil?) when is_struct(val) do
    val
    |> Map.from_struct()
    |> encode_json_value(omit_nil?)
  end

  defp encode_json_value(val, omit_nil?) when is_map(val) do
    Enum.reduce(val, %{}, fn {k, v}, acc ->
      encoded = encode_json_value(v, omit_nil?)

      if omit_nil? and is_nil(encoded) do
        acc
      else
        Map.put(acc, to_string(k), encoded)
      end
    end)
  end

  defp encode_json_value(val, omit_nil?) when is_list(val) do
    Enum.map(val, &encode_json_value(&1, omit_nil?))
  end

  defp encode_json_value(val, _omit_nil?) when is_atom(val) and val not in [nil, true, false],
    do: Atom.to_string(val)

  defp encode_json_value(val, _omit_nil?), do: val
end
