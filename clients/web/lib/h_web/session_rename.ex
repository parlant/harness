defmodule HWeb.SessionRename do
  @moduledoc "Renames a session using its existing command and returns the fresh session detail."

  alias HWeb.Backend

  @doc "Executes a `\"rename\"` command on `conversation_id` and fetches updated session detail."
  @spec rename(String.t(), pos_integer() | String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def rename(session_id, conversation_id, title) do
    envelope = %{
      "version" => 1,
      "request_id" => "hweb-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false),
      "command" => "rename",
      "conversation_id" => conversation_id,
      "args" => %{"title" => title}
    }

    with {:ok, _receipt} <- Backend.execute_command(session_id, envelope) do
      Backend.get_session_detail(session_id)
    end
  end
end
