defmodule HWeb.WorkspaceMedia do
  @moduledoc """
  Session-relative raster image and video references for assistant replies.

  The review reader enforces filesystem containment and size limits; this module
  restricts what the transcript can embed and verifies the returned media type.
  """
  use HWeb, :verified_routes

  @types %{
    ".png" => {:image, "image/png"},
    ".jpg" => {:image, "image/jpeg"},
    ".jpeg" => {:image, "image/jpeg"},
    ".gif" => {:image, "image/gif"},
    ".webp" => {:image, "image/webp"},
    ".mp4" => {:video, "video/mp4"},
    ".webm" => {:video, "video/webm"}
  }

  def from_reference(session_id, encoded_path) do
    with {:ok, path} <- HWeb.ReviewPath.from_reference(encoded_path),
         {:ok, {kind, _mime}} <- type(path) do
      url =
        path(%URI{}, ~p"/sessions/#{session_id}/review/file?#{%{path: path, preview: "media"}}")

      {:ok, {kind, url}}
    end
  end

  def type(path) when is_binary(path), do: Map.fetch(@types, String.downcase(Path.extname(path)))
  def type(_), do: :error
end
