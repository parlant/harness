defmodule H.Tools.Bash do
  @moduledoc """
  Core `bash` tool for executing shell commands via `H.ExecutionEnv.exec/3`.
  """

  @behaviour H.Tool

  @default_timeout_ms 120_000
  @min_timeout_ms 100
  @max_timeout_ms 600_000

  # ANSI/VT escape sequences:
  # - OSC: ESC ] ... (BEL | ST)
  # - DCS / SOS / PM / APC: ESC [PX^_] ... ST
  # - CSI: ESC [ params intermediates final
  # - 2-byte ESC sequences & charset designators
  @ansi_regex ~r/\e\][^\a\e]*(?:\a|\e\\)|\e[PX^_][^\e]*\e\\|\e\[[0-?]*[ -\/]*[@-~]|\e[@-Z\\-_]|\e[\(\)\*\+\-\.\/][0-9A-Za-z]/u
  # Non-printable C0/C1 control chars except \n (0x0A), \r (0x0D), \t (0x09)
  @control_regex ~r/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\x80-\x9F]/u
  @trailing_ws_regex ~r/[ \t]+$/m
  @excess_blank_lines_regex ~r/\n{3,}/

  @doc "Default bash execution timeout in milliseconds."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @impl true
  def name, do: "bash"

  @impl true
  def description do
    "Run a shell command. Set cwd to the root of the independent subproject or Git worktree you are working in, rather than prefixing the command with cd. H uses cwd to choose the workspace lease before the command starts; cd, git -C, and absolute paths do not change that lease. Output is bounded and sanitized by default; pass sanitize: false for raw output."
  end

  @impl true
  def parameters_schema do
    %{
      "type" => "object",
      "properties" => %{
        "cwd" => H.Tool.cwd_schema(),
        "command" => %{
          "type" => "string",
          "minLength" => 1,
          "description" =>
            "Shell command to execute from cwd. For example, use command `mix test` with cwd `/repo/apps/api`, not `cd apps/api && mix test` from `/repo`."
        },
        "timeout_ms" => %{
          "type" => "integer",
          "minimum" => @min_timeout_ms,
          "maximum" => @max_timeout_ms,
          "description" => "Optional timeout in milliseconds (100..600000)"
        },
        "sanitize" => %{
          "type" => "boolean",
          "default" => true,
          "description" =>
            "Strip ANSI color/escape sequences, carriage-return redraws, and noisy control characters from output to save tokens (default: true). Set to false for raw output."
        }
      },
      "required" => ["command"],
      "additionalProperties" => false
    }
  end

  @impl true
  def replay, do: :unsafe

  @impl true
  def mutating?, do: true

  @impl true
  def execute(args, context) when is_map(args) and is_map(context) do
    command = fetch_arg(args, "command", :command)
    sanitize? = sanitize_arg(args)

    timeout_ms =
      fetch_arg(args, "timeout_ms", :timeout_ms) || Map.get(context, :timeout_ms) ||
        @default_timeout_ms

    abort_ref = Map.get(context, :abort_ref)

    exec_opts =
      [timeout_ms: timeout_ms]
      |> maybe_put_opt(:abort_ref, abort_ref)
      |> maybe_put_on_output(Map.get(context, :on_output), sanitize?)

    case H.ExecutionEnv.exec(context.env, {:shell, command}, exec_opts) do
      {:ok, result} ->
        details = %{
          exit_code: result.exit_code,
          truncated: result.truncated,
          skipped_bytes: result.skipped_bytes,
          full_output_path: result.full_output_path,
          sanitized: sanitize?
        }

        text = format_exec_output(result, nil, sanitize?)

        if result.exit_code == 0 do
          {:ok,
           %{
             content: [%{"type" => "text", "text" => text}],
             details: details,
             is_error: false,
             diagnostic: nil
           }}
        else
          {:ok,
           %{
             content: [%{"type" => "text", "text" => text}],
             details: details,
             is_error: true,
             diagnostic: "exit_code"
           }}
        end

      {:error, %{reason: reason} = err} ->
        details = %{
          reason: to_string(reason),
          truncated: err.truncated,
          skipped_bytes: err.skipped_bytes,
          full_output_path: err.full_output_path,
          sanitized: sanitize?
        }

        reason_msg =
          case reason do
            :timeout -> "Command timed out after #{timeout_ms} ms"
            :aborted -> "Command aborted"
            other -> "Command failed: #{inspect(other)}"
          end

        text = format_exec_output(err, reason_msg, sanitize?)

        {:error,
         %{
           content: [%{"type" => "text", "text" => text}],
           details: details,
           is_error: true,
           diagnostic: to_string(reason)
         }}

      {:error, reason} ->
        {:error,
         %{
           content: [
             %{"type" => "text", "text" => "Command failed to start: #{inspect(reason)}"}
           ],
           details: %{reason: inspect(reason)},
           is_error: true,
           diagnostic: "exec_failed"
         }}
    end
  end

  @doc """
  Strips ANSI/VT escape sequences, noisy control characters, carriage-return
  progress overwrites, trailing horizontal whitespace, and excessive blank lines.
  """
  @spec sanitize_output(binary()) :: binary()
  def sanitize_output(output) when is_binary(output) do
    output
    |> strip_escape_and_control()
    |> resolve_carriage_returns()
    |> then(&Regex.replace(@trailing_ws_regex, &1, ""))
    |> then(&Regex.replace(@excess_blank_lines_regex, &1, "\n\n"))
  end

  defp strip_escape_and_control(text) do
    text
    |> String.replace_invalid("?")
    |> then(&Regex.replace(@ansi_regex, &1, ""))
    |> then(&Regex.replace(@control_regex, &1, ""))
  end

  defp resolve_carriage_returns(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      if String.contains?(line, "\r") do
        line
        |> String.split("\r")
        |> Enum.reject(&(&1 == ""))
        |> List.last("")
      else
        line
      end
    end)
  end

  defp sanitize_arg(args) do
    case fetch_arg(args, "sanitize", :sanitize) do
      false -> false
      _ -> true
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, val), do: Keyword.put(opts, key, val)

  defp maybe_put_on_output(opts, cb, sanitize?) when is_function(cb, 2) do
    counter = :atomics.new(1, signed: false)

    forwarder = fn chunk ->
      out = if sanitize?, do: strip_escape_and_control(chunk), else: chunk
      total = :atomics.add_get(counter, 1, byte_size(out))
      cb.(out, total)
    end

    Keyword.put(opts, :on_output, forwarder)
  end

  defp maybe_put_on_output(opts, cb, sanitize?) when is_function(cb, 1) do
    forwarder =
      if sanitize? do
        fn chunk -> cb.(strip_escape_and_control(chunk)) end
      else
        cb
      end

    Keyword.put(opts, :on_output, forwarder)
  end

  defp maybe_put_on_output(opts, _, _), do: opts

  defp format_exec_output(result, error_note, sanitize?) do
    raw_output = result.output || ""
    cleaned_output = if sanitize?, do: sanitize_output(raw_output), else: raw_output

    base =
      case cleaned_output do
        "" ->
          if(is_nil(error_note) and Map.get(result, :exit_code) == 0, do: "(no output)", else: "")

        out ->
          out
      end

    trunc_note =
      if result.truncated do
        "\n\n[Output truncated: #{result.skipped_bytes} bytes omitted. Full output: #{result.full_output_path}]"
      else
        ""
      end

    exit_note =
      cond do
        is_binary(error_note) ->
          if(base == "", do: error_note, else: "\n\n" <> error_note)

        Map.get(result, :exit_code, 0) != 0 ->
          msg = "Command exited with status #{result.exit_code}"
          if(base == "", do: msg, else: "\n\n" <> msg)

        true ->
          ""
      end

    base <> trunc_note <> exit_note
  end

  defp fetch_arg(args, str_key, atom_key) do
    case Map.fetch(args, str_key) do
      {:ok, val} -> val
      :error -> Map.get(args, atom_key)
    end
  end
end
