defmodule HWeb.ReviewFileController do
  @moduledoc """
  Authenticated owner endpoint serving workspace file chunks, ETag-guarded JSON
  payloads, and sandboxed media/HTML previews for file review.
  """
  use HWeb, :controller

  alias HWeb.{Backend, FilePane, WorkspaceMedia}

  def show(conn, %{"session_id" => sid, "path" => path, "preview" => "media"}) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, {mode, mime}} <- WorkspaceMedia.type(path),
         {:ok, %{kind: :media, mode: ^mode, mime: ^mime, bytes: bytes}} <-
           Backend.read_review_file(sid, path, "working") do
      preview(conn, mime, bytes)
    else
      _ -> send_resp(conn, 404, "Media unavailable")
    end
  end

  def show(conn, %{"session_id" => sid, "path" => path} = params) do
    source = Map.get(params, "source", "working")
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, read_opts} <- parse_offset(params),
         {:ok, file} <- Backend.read_review_file(sid, path, source, read_opts) do
      if params["preview"] == "1" do
        respond_preview(conn, file)
      else
        respond_json(conn, file)
      end
    else
      {:error, :invalid_offset} ->
        conn
        |> put_status(:bad_request)
        |> json(%{code: "invalid_offset", error: "Invalid byte offset."})

      {:error, reason} ->
        code =
          cond do
            reason in [:enoent, :not_in_head, :not_in_commit] -> "missing"
            reason == :file_too_large -> "too_large"
            true -> "unavailable"
          end

        conn
        |> put_status(:not_found)
        |> json(%{code: code, error: FilePane.error_message(reason)})
    end
  end

  def show(conn, _params), do: send_resp(conn, 400, "File path required")

  defp parse_offset(%{"offset" => raw}) when is_binary(raw) do
    case Integer.parse(raw) do
      {offset, ""} when offset >= 0 -> {:ok, [offset: offset]}
      _ -> {:error, :invalid_offset}
    end
  end

  defp parse_offset(%{"offset" => _}), do: {:error, :invalid_offset}
  defp parse_offset(_), do: {:ok, []}

  defp respond_json(
         conn,
         %{kind: :text_page, text: text, offset: offset, next_offset: next_offset} = file
       ) do
    payload = %{
      kind: "text_page",
      text: text,
      offset: offset,
      next_offset: next_offset
    }

    payload =
      case Map.get(file, :total_bytes) do
        total when is_integer(total) -> Map.put(payload, :total_bytes, total)
        _ -> payload
      end

    json(conn, payload)
  end

  defp respond_json(conn, %{revision: revision} = file) do
    etag = ~s("#{revision}")
    conn = put_resp_header(conn, "etag", etag)

    if etag in get_req_header(conn, "if-none-match") do
      send_resp(conn, 304, "")
    else
      view =
        case file do
          %{kind: :text, text: text, preview: preview} ->
            %{kind: "text", text: text, preview: preview && elem(preview, 0)}

          %{kind: :media, mode: mode} ->
            %{kind: "media", preview: mode}
        end

      json(conn, Map.put(view, :revision, revision))
    end
  end

  defp respond_preview(conn, %{kind: :text, preview: {_mode, mime}, text: text}),
    do: preview(conn, mime, text)

  defp respond_preview(conn, %{kind: :media, mime: mime, bytes: bytes}),
    do: preview(conn, mime, bytes)

  defp respond_preview(conn, _file), do: send_resp(conn, 404, "No preview available")

  # No workspace document should ever execute with the owner origin. Inline
  # styles/data images are enough to preview static HTML without requesting
  # arbitrary URLs (including authenticated URLs on this server).
  defp preview(conn, mime, bytes) do
    conn
    |> put_resp_header("cross-origin-resource-policy", "same-origin")
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header(
      "content-security-policy",
      "sandbox; default-src 'none'; frame-ancestors 'self'; style-src 'unsafe-inline'; img-src data:"
    )
    |> put_resp_header("x-frame-options", "SAMEORIGIN")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_resp_content_type(mime, nil)
    |> send_media(bytes)
  end

  # Media elements (notably Safari) may require byte ranges to play or seek.
  defp send_media(conn, bytes) do
    size = byte_size(bytes)
    conn = put_resp_header(conn, "accept-ranges", "bytes")

    case get_req_header(conn, "range") do
      ["bytes=" <> range] ->
        case byte_range(range, size) do
          {first, last} ->
            conn
            |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
            |> send_resp(206, binary_part(bytes, first, last - first + 1))

          nil ->
            conn |> put_resp_header("content-range", "bytes */#{size}") |> send_resp(416, "")
        end

      _ ->
        send_resp(conn, 200, bytes)
    end
  end

  defp byte_range(range, size) when size > 0 and byte_size(range) <= 40 do
    case String.split(range, "-", parts: 2) do
      ["", suffix] ->
        case Integer.parse(suffix) do
          {len, ""} when len > 0 -> {max(size - len, 0), size - 1}
          _ -> nil
        end

      [start, finish] ->
        with {first, ""} when first in 0..(size - 1)//1 <- Integer.parse(start),
             {last, ""} when last >= first <-
               if(finish == "", do: {size - 1, ""}, else: Integer.parse(finish)) do
          {first, min(last, size - 1)}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp byte_range(_, _), do: nil
end
