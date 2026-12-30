defmodule HWeb.Inspector do
  @moduledoc """
  Owner UI feedback goes to one coding session rooted at the configured web
  checkout, never to the workspace or branch currently on screen. A note is a
  normal write-only submission; only an explicit ask starts/queues work.
  """
  alias HWeb.Backend

  @session_id "web-ui-feedback"
  @root_conversation_id "1"
  @max_encoded 524_288

  @doc "Returns the dedicated session ID used for owner UI feedback."
  @spec session_id() :: String.t()
  def session_id, do: @session_id

  @doc "Returns the root conversation ID watched by the feedback inspector."
  @spec root_conversation_id() :: String.t()
  def root_conversation_id, do: @root_conversation_id

  @doc "Validates and submits a UI feedback note or agent prompt."
  @spec submit(map()) :: {:ok, map()} | {:error, term()}
  def submit(
        %{
          "action" => action,
          "note" => note,
          "path" => path,
          "target" => target,
          "request_id" => id
        } = params
      )
      when action in ["save", "ask"] and is_binary(note) and byte_size(note) in 1..8000 and
             is_binary(target) and byte_size(target) in 1..600 and is_binary(path) and
             byte_size(path) in 1..512 and is_binary(id) and byte_size(id) == 36 do
    with {:ok, cwd} <- fetch_workspace(),
         :ok <- validate_note_and_path(note, path),
         {:ok, images} <- image_blocks(params["image"]),
         {:ok, %{session: session}} <-
           Backend.create_session(%{
             "cwd" => cwd,
             "session_id" => @session_id,
             "title" => "Web UI feedback"
           }) do
      content = [
        %{
          "type" => "text",
          "text" => "Web UI feedback · #{path}\nElement: #{target}\n\n#{String.trim(note)}"
        }
        | images
      ]

      Backend.execute_command(@session_id, %{
        "version" => 1,
        "command" => "submit",
        "conversation_id" => session.root_conversation_id,
        "request_id" => "inspector-" <> id,
        "args" => %{
          "type" => if(action == "ask", do: "input", else: "write"),
          "content" => content
        }
      })
    end
  end

  def submit(_), do: {:error, :invalid_feedback}

  @doc "Decodes a conversation snapshot JSON frame into recent `{kind, text}` previews."
  @spec decode_snapshot_previews(binary()) :: {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def decode_snapshot_previews(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, %{"entries" => entries}} when is_list(entries) ->
        {:ok, extract_previews(entries)}

      {:ok, _} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Decodes a conversation commit frame into `{prev_seq, previews}`."
  @spec decode_commit_previews(binary()) ::
          {:ok, integer() | nil, [{String.t(), String.t()}]} | {:error, term()}
  def decode_commit_previews(json) when is_binary(json) do
    case JSON.decode(json) do
      {:ok, frame} when is_map(frame) ->
        entries = if is_list(frame["appended_entries"]), do: frame["appended_entries"], else: []
        {:ok, frame["prev_seq"], extract_previews(entries)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Extracts bounded 400-character `{kind, preview_text}` pairs from transcript entries."
  @spec extract_previews([map()]) :: [{String.t(), String.t()}]
  def extract_previews(entries) when is_list(entries) do
    for %{"kind" => kind, "data" => data} <- entries,
        kind in ["user", "assistant"],
        is_map(data),
        text = preview(data),
        text != "",
        do: {kind, text}
  end

  defp fetch_workspace do
    case Application.get_env(:harness_web, :inspector_workspace) do
      cwd when is_binary(cwd) -> {:ok, cwd}
      _ -> {:error, :invalid_feedback}
    end
  end

  defp validate_note_and_path(note, path) do
    if String.trim(note) != "" and String.starts_with?(path, "/") and
         not String.contains?(path, ["?", "#", "\n"]) do
      :ok
    else
      {:error, :invalid_feedback}
    end
  end

  defp image_blocks(nil), do: {:ok, []}

  defp image_blocks(data) when is_binary(data) and byte_size(data) <= @max_encoded do
    case Base.decode64(data) do
      {:ok, <<255, 216, 255, _::binary>> = bytes} ->
        if :binary.last(bytes) == 217 and :binary.at(bytes, byte_size(bytes) - 2) == 255 do
          {:ok,
           [
             %{
               "type" => "image",
               "encoding" => "base64",
               "media_type" => "image/jpeg",
               "data" => data
             }
           ]}
        else
          {:error, :invalid_image}
        end

      _ ->
        {:error, :invalid_image}
    end
  end

  defp image_blocks(_), do: {:error, :invalid_image}

  defp preview(data) do
    (data["content"] || data["text"])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => text} when is_binary(text) -> [text]
      text when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
    |> String.slice(0, 400)
  end
end
