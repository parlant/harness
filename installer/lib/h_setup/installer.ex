defmodule HSetup.Installer do
  @moduledoc """
  Downloads, verifies, and atomically installs signed Harness (H) release bundles.
  """

  alias HSetup.Installer.Bundle
  alias HSetup.SshSig

  @default_latest_url "https://gitlab.com/parlant-co/harness/-/releases/permalink/latest/downloads"
  @default_tag_template "https://gitlab.com/parlant-co/harness/-/releases/v%{version}/downloads"
  @max_redirects 5
  @default_preferred_bin_dirs ["/usr/local/bin", "/opt/local/bin", "/opt/homebrew/bin"]

  @type options :: %{
          version: String.t(),
          release_url: String.t() | nil,
          prefix: String.t(),
          bin_dir: String.t(),
          data_dir: String.t(),
          service: boolean(),
          signer_pubkey: String.t(),
          target: {String.t(), String.t()} | nil,
          log: (String.t() -> any())
        }

  @doc """
  Runs the full verified download, extraction, atomic switch, and optional service setup.
  """
  @spec run(options()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Map.get(opts, :log, fn _ -> :ok end)

    with {:ok, {os, arch}} <- resolve_target(Map.get(opts, :target)),
         {:ok, base_url} <- resolve_base_url(opts),
         :ok <- ensure_http_started(),
         _ <- log.("Fetching release manifest from #{base_url}"),
         {:ok, sums_bin} <- http_get("#{base_url}/SHA256SUMS"),
         {:ok, sig_bin} <- http_get("#{base_url}/SHA256SUMS.sig"),
         :ok <- SshSig.verify(sums_bin, sig_bin, opts.signer_pubkey, "file"),
         {:ok, {expected_sha, tarball}} <- select_artifact(sums_bin, os, arch),
         _ <- log.("Downloading #{tarball}..."),
         {:ok, tarball_bin} <- http_get("#{base_url}/#{tarball}"),
         :ok <- verify_sha256(tarball_bin, expected_sha, tarball),
         {:ok, result} <- Bundle.install_tarball(tarball_bin, tarball, os, opts) do
      {:ok, result}
    end
  end

  @doc """
  Selects the symlink bin directory by cascading writable `PATH` locations:

  1. Preferred standard locations on `PATH` and writable: `/usr/local/bin`, `/opt/local/bin`,
     `/opt/homebrew/bin`, then `~/.local/bin` (writable or creatable under writable `~/.local` / `~`).
  2. Any other existing user-writable directory on `PATH` (excluding OS system directories,
     toolchain shims/cellars/ERTS dirs, relative paths, and `~/.bin`).
  3. `~/.bin` if on `PATH` and writable.
  4. Off-`PATH` fallback: writable preferred standard locations, then existing writable
     `~/.local/bin`, and `~/.bin` strictly as the last resort.
  """
  @spec select_bin_dir(keyword()) :: String.t()
  def select_bin_dir(opts \\ []) do
    explicit = Keyword.get(opts, :explicit) || System.get_env("H_BIN_DIR")

    if is_binary(explicit) and explicit != "" do
      Path.expand(explicit)
    else
      home = Keyword.get(opts, :home) || System.user_home!()
      home_norm = normalize_dir(home)
      raw_path = Keyword.get(opts, :path, System.get_env("PATH") || "")
      path_entries = String.split(raw_path, ":", trim: true)
      norm_entries = Enum.map(path_entries, &normalize_dir/1)
      path_set = MapSet.new(norm_entries)

      preferred =
        Keyword.get_lazy(opts, :preferred, fn ->
          case System.get_env("H_PREFERRED_BIN_DIRS") do
            nil -> @default_preferred_bin_dirs
            "" -> @default_preferred_bin_dirs
            raw -> String.split(raw, ":", trim: true)
          end
        end)
        |> Enum.map(&normalize_dir/1)

      local_bin = normalize_dir(Path.join(home_norm, ".local/bin"))
      home_bin = normalize_dir(Path.join(home_norm, ".bin"))

      find_preferred_on_path(preferred, path_set) ||
        if(MapSet.member?(path_set, local_bin) and local_bin_usable?(local_bin, home_norm),
          do: local_bin
        ) ||
        find_other_writable_on_path(path_entries, norm_entries, home_bin) ||
        if(MapSet.member?(path_set, home_bin) and writable_dir?(home_bin), do: home_bin) ||
        Enum.find(preferred, &writable_dir?/1) ||
        if(writable_dir?(local_bin), do: local_bin) ||
        home_bin
    end
  end

  @doc """
  Detects `{os, arch}` from the running BEAM system architecture.
  """
  @spec detect_target() :: {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def detect_target do
    os =
      case :os.type() do
        {:unix, :darwin} -> {:ok, "darwin"}
        {:unix, :linux} -> {:ok, "linux"}
        other -> {:error, "unsupported OS: #{inspect(other)} (supported: macOS, Linux)"}
      end

    arch_str = :erlang.system_info(:system_architecture) |> List.to_string() |> String.downcase()

    arch =
      cond do
        String.starts_with?(arch_str, "aarch64") or String.starts_with?(arch_str, "arm64") ->
          {:ok, "arm64"}

        String.starts_with?(arch_str, "x86_64") or String.starts_with?(arch_str, "amd64") ->
          {:ok, "x86_64"}

        true ->
          {:error, "unsupported architecture: #{arch_str} (supported: arm64, x86_64)"}
      end

    with {:ok, o} <- os, {:ok, a} <- arch, do: {:ok, {o, a}}
  end

  @doc """
  Parses an authenticated `SHA256SUMS` file and returns `{expected_hex_sha256, filename}`
  for `-{os}-{arch}.tar.gz`.
  """
  @spec select_artifact(binary(), String.t(), String.t()) ::
          {:ok, {String.t(), String.t()}} | {:error, String.t()}
  def select_artifact(sums_bin, os, arch) do
    suffix = "-#{os}-#{arch}.tar.gz"

    sums_bin
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.find_value(fn line ->
      case String.split(String.trim(line), ~r/\s+/, parts: 2) do
        [sha, raw_name] ->
          name = String.trim_leading(raw_name, "*")

          if String.ends_with?(name, suffix) and byte_size(name) > byte_size(suffix) do
            {String.downcase(sha), name}
          end

        _ ->
          nil
      end
    end)
    |> case do
      nil ->
        {:error, "no release artifact for #{os}-#{arch} in SHA256SUMS"}

      {sha, name} ->
        with :ok <- validate_sha_hex(sha),
             :ok <- validate_artifact_name(name) do
          {:ok, {sha, name}}
        end
    end
  end

  defp find_preferred_on_path(preferred, path_set) do
    Enum.find(preferred, fn dir ->
      MapSet.member?(path_set, dir) and writable_dir?(dir)
    end)
  end

  defp find_other_writable_on_path(raw_entries, norm_entries, home_bin) do
    Enum.zip(raw_entries, norm_entries)
    |> Enum.find_value(fn {raw, norm} ->
      if not excluded_path_dir?(raw, norm, home_bin) and writable_dir?(norm) do
        norm
      end
    end)
  end

  defp normalize_dir(dir) do
    expanded = Path.expand(dir)

    case String.trim_trailing(expanded, "/") do
      "" -> "/"
      trimmed -> trimmed
    end
  end

  defp writable_dir?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :directory, access: access}} when access in [:read_write, :write] ->
        true

      _ ->
        false
    end
  end

  defp local_bin_usable?(local_bin, home_norm) do
    cond do
      writable_dir?(local_bin) ->
        true

      match?({:ok, _}, File.lstat(local_bin)) ->
        false

      true ->
        local_dir = Path.join(home_norm, ".local")

        writable_dir?(local_dir) or
          (match?({:error, :enoent}, File.lstat(local_dir)) and writable_dir?(home_norm))
    end
  end

  defp excluded_path_dir?(raw, norm, home_bin) do
    cond do
      raw == "" or not String.starts_with?(raw, "/") ->
        true

      norm in ["/", "/bin", "/usr/bin", "/sbin", "/usr/sbin", home_bin] ->
        true

      String.starts_with?(norm, ["/System/", "/Library/", "/var/run/"]) ->
        true

      String.ends_with?(norm, ["/.cargo/bin", "/node_modules/.bin"]) ->
        true

      true ->
        parts = Path.split(norm)

        "Cellar" in parts or "shims" in parts or
          Enum.any?(parts, &String.starts_with?(&1, "erts-"))
    end
  end

  defp resolve_target(nil), do: detect_target()

  defp resolve_target({os, arch}) when os in ["darwin", "linux"] and arch in ["arm64", "x86_64"],
    do: {:ok, {os, arch}}

  defp resolve_target(other), do: {:error, "unsupported target: #{inspect(other)}"}

  defp resolve_base_url(%{release_url: url}) when is_binary(url) and url != "" do
    {:ok, String.trim_trailing(url, "/")}
  end

  defp resolve_base_url(%{version: "latest"}), do: {:ok, @default_latest_url}

  defp resolve_base_url(%{version: ver}) when is_binary(ver) do
    clean = String.trim_leading(ver, "v")

    if Regex.match?(~r/^[0-9A-Za-z][0-9A-Za-z._-]*$/, clean) do
      {:ok, String.replace(@default_tag_template, "%{version}", clean)}
    else
      {:error, "invalid version string: #{inspect(ver)}"}
    end
  end

  defp ensure_http_started do
    with {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      :ok
    else
      {:error, reason} -> {:error, "failed to start HTTP/TLS applications: #{inspect(reason)}"}
    end
  end

  defp http_get(url, redirects_left \\ @max_redirects)

  defp http_get(_url, 0), do: {:error, "too many HTTP redirects"}

  defp http_get(url, redirects_left) do
    uri = URI.parse(url)

    with :ok <- validate_url_scheme(uri) do
      http_opts = build_http_opts(uri)
      headers = [{~c"user-agent", ~c"h_setup/0.3.1"}]

      case :httpc.request(:get, {String.to_charlist(url), headers}, http_opts,
             body_format: :binary
           ) do
        {:ok, {{_, status, _}, _resp_headers, body}} when status in 200..299 ->
          {:ok, body}

        {:ok, {{_, status, _}, resp_headers, _body}} when status in [301, 302, 303, 307, 308] ->
          case find_header(resp_headers, "location") do
            nil ->
              {:error, "HTTP #{status} redirect missing Location header for #{url}"}

            location ->
              next_url = URI.merge(uri, location) |> URI.to_string()
              http_get(next_url, redirects_left - 1)
          end

        {:ok, {{_, status, _}, _resp_headers, _body}} ->
          {:error, "HTTP #{status} downloading #{url}"}

        {:error, reason} ->
          {:error, "network error downloading #{url}: #{inspect(reason)}"}
      end
    end
  end

  defp validate_url_scheme(%URI{scheme: "https", host: host}) when is_binary(host) and host != "",
    do: :ok

  defp validate_url_scheme(%URI{scheme: "http", host: host})
       when host in ["127.0.0.1", "localhost", "::1"], do: :ok

  defp validate_url_scheme(%URI{scheme: scheme, host: host}) do
    {:error, "refusing insecure URL #{scheme}://#{host} (HTTPS required except loopback)"}
  end

  defp build_http_opts(%URI{scheme: "https", host: host}) do
    ssl_opts = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 3,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    [ssl: ssl_opts, autoredirect: false, timeout: 60_000, connect_timeout: 15_000]
  end

  defp build_http_opts(_uri) do
    [autoredirect: false, timeout: 60_000, connect_timeout: 15_000]
  end

  defp find_header(headers, name) do
    target = String.downcase(name)

    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(List.to_string(k)) == target, do: List.to_string(v)
    end)
  end

  defp validate_sha_hex(sha) do
    if Regex.match?(~r/^[0-9a-f]{64}$/, sha) do
      :ok
    else
      {:error, "malformed SHA-256 digest in SHA256SUMS: #{inspect(sha)}"}
    end
  end

  defp validate_artifact_name(name) do
    if String.contains?(name, ["/", "\\", ".."]) or String.starts_with?(name, "-") or name == "" do
      {:error, "invalid artifact filename in SHA256SUMS: #{inspect(name)}"}
    else
      :ok
    end
  end

  defp verify_sha256(bin, expected_sha, tarball) do
    actual = :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

    if actual === expected_sha do
      :ok
    else
      {:error, "SHA-256 mismatch for #{tarball} (expected #{expected_sha}, got #{actual})"}
    end
  end
end
