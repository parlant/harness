defmodule H.CodeMode.Catalogue.Page do
  @moduledoc false

  alias H.CodeMode.Catalogue.Snapshot

  @max_bytes 131_072

  def options(opts, allowed, default_limit \\ 5) do
    if is_list(opts) and Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [] and
         length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))) do
      values = %{
        limit: Keyword.get(opts, :limit, default_limit),
        max_bytes: Keyword.get(opts, :max_bytes, 65_536),
        cursor: Keyword.get(opts, :cursor),
        namespace: Keyword.get(opts, :namespace),
        include: Keyword.get(opts, :include, 0)
      }

      cond do
        not (is_integer(values.limit) and values.limit in 1..20) ->
          {:error, "limit must be an integer in 1..20"}

        not (is_integer(values.max_bytes) and values.max_bytes in 512..@max_bytes) ->
          {:error, "max_bytes must be an integer in 512..131072"}

        not (is_nil(values.namespace) or valid_namespace?(values.namespace)) ->
          {:error, "invalid namespace"}

        not (is_integer(values.include) and values.include in 0..2) ->
          {:error, "include must be an integer in 0..2"}

        true ->
          {:ok, values}
      end
    else
      {:error, "unsupported catalogue options"}
    end
  end

  def valid_namespace?(name) when is_binary(name) and byte_size(name) in 1..64,
    do: String.valid?(name) and Regex.match?(~r/^[a-z][a-z0-9_]*$/, name)

  def valid_namespace?(_), do: false

  def render(items, key, revision, request, opts) do
    with {:ok, page} <- prepare(items, key, revision, request, opts) do
      render_prepared(page, opts.max_bytes)
    end
  end

  # Preparation validates cursors even for batch operations that will not fit.
  # Retain only the requested page, not another copy of the ranked corpus.
  def prepare(items, key, revision, request, opts) do
    binding = Snapshot.digest(request)

    with {:ok, offset} <- offset(opts.cursor, revision, binding, length(items)) do
      {:ok,
       %{
         items: Enum.slice(items, offset, opts.limit),
         context: {key, revision, binding},
         position: {offset, length(items)}
       }}
    end
  end

  def render_prepared(page, max_bytes) do
    fit(page.items, page.context, page.position, max_bytes)
  end

  # Bounded display hints are never a replacement for complete describe schemas.
  def compact_text(nil, _, _), do: {"", false}

  def compact_text(text, bytes, words) do
    parts = String.split(text, ~r/\s+/u, trim: true)
    word_bounded = parts |> Enum.take(words) |> Enum.join(" ")
    prefix = binary_part(word_bounded, 0, min(byte_size(word_bounded), bytes))
    bounded = valid_utf8_prefix(prefix)
    {bounded, length(parts) > words or byte_size(word_bounded) > bytes}
  end

  defp valid_utf8_prefix(text) do
    if String.valid?(text),
      do: text,
      else: valid_utf8_prefix(binary_part(text, 0, byte_size(text) - 1))
  end

  defp fit(items, context, position, max_bytes) do
    response = response(items, context, position)

    cond do
      byte_size(JSON.encode!(response)) <= max_bytes -> {:ok, response}
      length(items) > 1 -> fit(Enum.drop(items, -1), context, position, max_bytes)
      true -> {:error, "response budget too small for a complete item"}
    end
  end

  defp response(items, {key, revision, binding}, {offset, total}) do
    next = offset + length(items)
    truncated = next < total

    %{
      "revision" => revision,
      key => items,
      "truncated" => truncated,
      "next_cursor" => if(truncated, do: encode(revision, binding, next), else: nil)
    }
  end

  defp encode(revision, binding, offset) do
    Base.url_encode64(JSON.encode!([revision, binding, offset]), padding: false)
  end

  defp offset(nil, _, _, _), do: {:ok, 0}

  defp offset(cursor, revision, binding, total)
       when is_binary(cursor) and byte_size(cursor) <= 512 do
    with {:ok, json} <- Base.url_decode64(cursor, padding: false),
         {:ok, [^revision, ^binding, offset]} <- JSON.decode(json),
         true <- is_integer(offset) and offset >= 0 and offset < total do
      {:ok, offset}
    else
      _ -> {:error, "invalid or stale catalogue cursor"}
    end
  end

  defp offset(_, _, _, _), do: {:error, "invalid or stale catalogue cursor"}
end
