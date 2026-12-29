defmodule Extensions.EditorHost.Broker.Response do
  @moduledoc false

  @spec validate(map(), map(), pos_integer()) :: {:ok, map()} | {:error, map()}
  def validate(response, inv, max_summary_bytes) do
    with :ok <- check_response_generation(response, inv.generation),
         :ok <- check_response_invocation(response, inv.id) do
      status = H.Schema.get_field(response, :status) || "ok"

      case status do
        "revision_mismatch" ->
          revision_mismatch_payload(inv, H.Schema.get_field(response, :actual_revision))

        "error" ->
          diag = sanitize_diagnostic(H.Schema.get_field(response, :diagnostic))
          msg = sanitize_text(H.Schema.get_field(response, :message) || "Editor host error.")
          {:error, error_payload(diag, msg)}

        "ok" ->
          build_ok_response(response, inv, max_summary_bytes)

        _ ->
          {:error, error_payload("malformed_host_response", "Host returned unsupported status.")}
      end
    else
      {:error, reason, message} ->
        {:error, error_payload(reason, message)}
    end
  end

  @spec error_payload(String.t(), String.t()) :: map()
  def error_payload(diagnostic, message) do
    %{
      content: [%{"type" => "text", "text" => message}],
      details: %{"reason" => diagnostic},
      is_error: true,
      diagnostic: diagnostic
    }
  end

  defp build_ok_response(response, inv, max_summary_bytes) do
    summary = H.Schema.get_field(response, :summary)
    revision = H.Schema.get_field(response, :revision) || inv.args["expected_revision"]
    line_count = H.Schema.get_field(response, :line_count)
    dirty = H.Schema.get_field(response, :dirty)

    cond do
      not is_binary(summary) or not String.valid?(summary) ->
        {:error,
         error_payload("malformed_host_response", "Host summary must be valid UTF-8 text.")}

      byte_size(summary) > max_summary_bytes ->
        {:error,
         error_payload(
           "response_too_large",
           "Host summary exceeds max_summary_bytes (#{max_summary_bytes})."
         )}

      revision != inv.args["expected_revision"] ->
        revision_mismatch_payload(inv, revision)

      true ->
        clean_summary = sanitize_text(summary)

        if byte_size(clean_summary) > max_summary_bytes do
          {:error,
           error_payload(
             "response_too_large",
             "Host summary exceeds max_summary_bytes (#{max_summary_bytes})."
           )}
        else
          details = %{
            "path" => inv.args["path"],
            "revision" => inv.args["expected_revision"],
            "host_generation" => inv.generation,
            "bytes" => byte_size(clean_summary)
          }

          details =
            if is_integer(line_count) and line_count >= 0,
              do: Map.put(details, "line_count", line_count),
              else: details

          details =
            if is_boolean(dirty),
              do: Map.put(details, "dirty", dirty),
              else: details

          {:ok,
           %{
             content: [%{"type" => "text", "text" => clean_summary}],
             details: details,
             is_error: false,
             diagnostic: nil
           }}
        end
    end
  end

  defp revision_mismatch_payload(inv, raw_actual_rev) do
    actual_rev =
      case raw_actual_rev do
        nil -> ""
        val when is_binary(val) -> sanitize_text(val)
        val -> sanitize_text(to_string(val))
      end

    {:error,
     %{
       content: [
         %{
           "type" => "text",
           "text" =>
             "Buffer revision mismatch for #{inv.args["path"]}: expected #{inv.args["expected_revision"]}" <>
               if(actual_rev != "", do: ", actual #{actual_rev}", else: "")
         }
       ],
       details: %{
         "reason" => "revision_mismatch",
         "path" => inv.args["path"],
         "expected_revision" => inv.args["expected_revision"],
         "actual_revision" => if(actual_rev == "", do: nil, else: actual_rev),
         "host_generation" => inv.generation
       },
       is_error: true,
       diagnostic: "revision_mismatch"
     }}
  end

  defp check_response_generation(response, expected_gen) do
    case H.Schema.get_field(response, :host_generation) do
      nil -> :ok
      ^expected_gen -> :ok
      _ -> {:error, "stale_host_generation", "Host response generation did not match."}
    end
  end

  defp check_response_invocation(response, expected_id) do
    case H.Schema.get_field(response, :invocation_id) do
      nil -> :ok
      ^expected_id -> :ok
      _ -> {:error, "malformed_host_response", "Host response invocation_id did not match."}
    end
  end

  defp sanitize_text(text) when is_binary(text) do
    text
    |> String.replace_invalid()
    |> H.Credentials.sanitize()
    |> strip_active_html()
    |> strip_controls()
  end

  defp sanitize_text(_), do: ""

  defp strip_active_html(text) do
    text
    |> String.replace(~r/<script\b[^>]*>.*?<\/script>/is, "")
    |> String.replace(~r/<iframe\b[^>]*>.*?<\/iframe>/is, "")
    |> String.replace(~r/\son[a-z]+\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)/i, "")
  end

  defp strip_controls(text) do
    # Preserve \n (10) and \t (9); strip ANSI CSI/OSC sequences and other C0/C1/DEL control chars
    text
    |> String.replace(~r/\x1B\[[0-9;?]*[ -\/]*[@-~]/, "")
    |> String.replace(~r/\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)/, "")
    |> String.replace(~r/[\x00-\x08\x0B-\x1F\x7F]/, "")
  end

  defp sanitize_diagnostic(diag) when is_binary(diag) do
    case Regex.run(~r/\A[a-z][a-z0-9_]{0,47}\z/, diag) do
      [valid] -> valid
      _ -> "host_error"
    end
  end

  defp sanitize_diagnostic(_), do: "host_error"
end
