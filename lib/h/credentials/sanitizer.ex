defmodule H.Credentials.Sanitizer do
  @moduledoc false

  alias H.Credentials.{CacheEntry, Redacted}

  @sensitive_keys MapSet.new([
                    "access",
                    "accesstoken",
                    "access_token",
                    "api_key",
                    "api_token",
                    "authorization",
                    "credential",
                    "credentials",
                    "refresh",
                    "refreshtoken",
                    "secret",
                    "x-goog-api-key",
                    "key",
                    "token"
                  ])

  @spec sanitize(term()) :: term()
  def sanitize(%Redacted{}), do: "[REDACTED]"
  def sanitize(%CacheEntry{}), do: "[REDACTED]"

  def sanitize(%_{} = struct) do
    if is_exception(struct) do
      struct |> Exception.message() |> sanitize_binary()
    else
      struct |> Map.from_struct() |> sanitize()
    end
  end

  def sanitize(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      if sensitive_key?(key) do
        {key, "[REDACTED]"}
      else
        {key, sanitize(value)}
      end
    end)
  end

  def sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)

  def sanitize({key, value}) when is_binary(key) or is_atom(key) do
    {key, if(sensitive_key?(key), do: "[REDACTED]", else: sanitize(value))}
  end

  def sanitize(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> sanitize() |> List.to_tuple()
  end

  def sanitize(binary) when is_binary(binary), do: sanitize_binary(binary)
  def sanitize(other), do: other

  defp sensitive_key?(key) when is_atom(key) or is_binary(key) do
    normalized = key |> to_string() |> String.downcase()

    MapSet.member?(@sensitive_keys, normalized) or
      String.ends_with?(normalized, ["_token", "_key", "_secret", "_password"])
  end

  defp sensitive_key?(_), do: false

  defp sanitize_binary(text) do
    text
    |> String.replace(~r/(Bearer\s+)[A-Za-z0-9._\-\+\/=]+/i, "\\1[REDACTED]")
    |> String.replace(
      ~r/((?:access[_-]?token|refresh[_-]?token|x-goog-api-key|api_key|key|token|secret)["']?\s*[:=]\s*["']?)[^\s"',}]+/i,
      "\\1[REDACTED]"
    )
    |> String.replace(~r/\bsk-[A-Za-z0-9._\-]{8,}\b/, "[REDACTED]")
    |> String.replace(~r/\bAIza[A-Za-z0-9_-]{20,}\b/, "[REDACTED]")
    |> String.replace(~r/\bya29\.[A-Za-z0-9._\-]{8,}\b/, "[REDACTED]")
  end
end
