defmodule HWeb.ReviewPath do
  @moduledoc "Validates workspace-relative path references before making review links."

  def from_reference(encoded) when is_binary(encoded) and byte_size(encoded) <= 12_288 do
    path = URI.decode(encoded)
    if valid?(path), do: {:ok, path}, else: :error
  end

  def from_reference(_), do: :error

  def valid?(path) when is_binary(path) and byte_size(path) in 1..4096 do
    String.valid?(path) and not String.contains?(path, [<<0>>, "\r", "\n", "\\"]) and
      Enum.all?(String.split(path, "/"), fn part ->
        part not in ["", ".", ".."] and String.downcase(part) != ".git"
      end)
  end

  def valid?(_), do: false
end
