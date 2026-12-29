defmodule HWeb.SlashCommands do
  @moduledoc """
  Slash command registry, parser, and static argument completion helpers for `HWeb`.

  Keeps command metadata and input parsing pure and reusable across `SessionLive`
  and client-side completion scripts, while delegating POSIX/workspace path
  completions to `HWeb.PathCompletion`.
  """

  alias HWeb.PathCompletion

  @thinking_levels ~w(off minimal low medium high xhigh)
  @attention_args ~w(on off)
  @archive_args ~w(force off)
  @approval_args ~w(never mutating)
  @budget_args ~w(clear)

  @commands [
    %{
      name: "/help",
      usage: "/help",
      arg_hint: nil,
      takes_arg: false,
      description: "Show available slash commands"
    },
    %{
      name: "/tree",
      usage: "/tree",
      arg_hint: nil,
      takes_arg: false,
      description: "Browse turn-step session tree"
    },
    %{
      name: "/branches",
      usage: "/branches",
      arg_hint: nil,
      takes_arg: false,
      description: "Browse conversation branches (alias for /tree)"
    },
    %{
      name: "/conv",
      usage: "/conv <id>",
      arg_hint: "<id>",
      takes_arg: true,
      description: "Switch to conversation by ID"
    },
    %{
      name: "/branch",
      usage: "/branch [<entry_id>]",
      arg_hint: "[<entry_id>]",
      takes_arg: true,
      description: "Fork conversation after an entry"
    },
    %{
      name: "/fork",
      usage: "/fork [<user_entry_id> | cancel]",
      arg_hint: "[<entry_id> | cancel]",
      takes_arg: true,
      description: "Edit an earlier user prompt on a new branch"
    },
    %{
      name: "/cwd",
      usage: "/cwd [<dir>]",
      arg_hint: "[<dir>]",
      takes_arg: true,
      description: "Show workspace directory or fork session into <dir>"
    },
    %{
      name: "/new",
      usage: "/new",
      arg_hint: nil,
      takes_arg: false,
      description: "Create a new session in this workspace"
    },
    %{
      name: "/inbox",
      usage: "/inbox",
      arg_hint: nil,
      takes_arg: false,
      description: "Navigate to Inbox"
    },
    %{
      name: "/workspaces",
      usage: "/workspaces",
      arg_hint: nil,
      takes_arg: false,
      description: "Navigate to Workspaces"
    },
    %{
      name: "/resume",
      usage: "/resume",
      arg_hint: nil,
      takes_arg: false,
      description: "Open session switcher"
    },
    %{
      name: "/sessions",
      usage: "/sessions",
      arg_hint: nil,
      takes_arg: false,
      description: "Open session switcher (alias for /resume)"
    },
    %{
      name: "/parent",
      usage: "/parent",
      arg_hint: nil,
      takes_arg: false,
      description: "Navigate to parent session"
    },
    %{
      name: "/review",
      usage: "/review [<file>]",
      arg_hint: "[<file>]",
      takes_arg: true,
      description: "Browse workspace files or preview one file beside the conversation"
    },
    %{
      name: "/files",
      usage: "/files [<file>]",
      arg_hint: "[<file>]",
      takes_arg: true,
      description: "Open workspace file review (alias for /review)"
    },
    %{
      name: "/model",
      usage: "/model [<model_id>]",
      arg_hint: "[<model_id>]",
      takes_arg: true,
      description: "Switch model or open Agent settings"
    },
    %{
      name: "/thinking",
      usage: "/thinking [<level>]",
      arg_hint: "[off|minimal|low|medium|high|xhigh]",
      takes_arg: true,
      description: "Set reasoning effort or open Agent settings"
    },
    %{
      name: "/compact",
      usage: "/compact [<instructions>]",
      arg_hint: "[<instructions>]",
      takes_arg: true,
      description: "Compact conversation history"
    },
    %{
      name: "/continue",
      usage: "/continue",
      arg_hint: nil,
      takes_arg: false,
      description: "Continue conversation"
    },
    %{
      name: "/abort",
      usage: "/abort [<task_id>]",
      arg_hint: "[<task_id>]",
      takes_arg: true,
      description: "Abort active work (or a specific task ID) in this conversation"
    },
    %{
      name: "/stop",
      usage: "/stop",
      arg_hint: nil,
      takes_arg: false,
      description: "Stop active work across all conversations"
    },
    %{
      name: "/dequeue",
      usage: "/dequeue",
      arg_hint: nil,
      takes_arg: false,
      description: "Withdraw queued prompts back into draft"
    },
    %{
      name: "/name",
      usage: "/name [<title>]",
      arg_hint: "[<title>]",
      takes_arg: true,
      description: "Show or rename session title"
    },
    %{
      name: "/attention",
      usage: "/attention [on|off]",
      arg_hint: "[on|off]",
      takes_arg: true,
      description: "Toggle or set needs_attention flag"
    },
    %{
      name: "/archive",
      usage: "/archive [force|off]",
      arg_hint: "[force|off]",
      takes_arg: true,
      description: "Archive (or unarchive) this session"
    },
    %{
      name: "/steer",
      usage: "/steer <message>",
      arg_hint: "<message>",
      takes_arg: true,
      description: "Steer the active run"
    },
    %{
      name: "/follow-up",
      usage: "/follow-up <message>",
      arg_hint: "<message>",
      takes_arg: true,
      description: "Queue follow-up message"
    },
    %{
      name: "/harness",
      usage: "/harness",
      arg_hint: nil,
      takes_arg: false,
      description: "Show session harness profile and extension status"
    },
    %{
      name: "/budget",
      usage: "/budget [turns=N] [cost=USD] [ms=N] | clear",
      arg_hint: "[turns=N cost=USD ms=N | clear]",
      takes_arg: true,
      description: "Show, configure, or clear conversation run budget"
    },
    %{
      name: "/approve",
      usage: "/approve <task_id> [<reason>]",
      arg_hint: "<task_id> [<reason>]",
      takes_arg: true,
      description: "Approve a waiting tool call"
    },
    %{
      name: "/deny",
      usage: "/deny <task_id> [<reason>]",
      arg_hint: "<task_id> [<reason>]",
      takes_arg: true,
      description: "Deny a waiting tool call"
    },
    %{
      name: "/approval",
      usage: "/approval [never|mutating|tools=<t1,t2>]",
      arg_hint: "[never|mutating|tools=t1,t2]",
      takes_arg: true,
      description: "Show or configure tool approval policy"
    }
  ]

  @command_names MapSet.new(Enum.map(@commands, & &1.name))

  @doc "Returns all supported web slash command specs."
  @spec all() :: [map()]
  def all, do: @commands

  @doc "Returns the supported reasoning/thinking levels."
  @spec thinking_levels() :: [String.t()]
  def thinking_levels, do: @thinking_levels

  @doc """
  Builds JSON-serializable client completion metadata for the composer hook.
  """
  @spec client_metadata(map()) :: map()
  def client_metadata(model_groups) when is_map(model_groups) do
    models =
      model_groups
      |> Map.values()
      |> List.flatten()
      |> Enum.map(fn m ->
        %{
          id: m.id,
          label: m[:name] || m.id,
          provider: m[:provider] || ""
        }
      end)
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(& &1.id)

    %{
      commands: @commands,
      thinking_levels: @thinking_levels,
      attention_args: @attention_args,
      archive_args: @archive_args,
      approval_args: @approval_args,
      budget_args: @budget_args,
      models: models
    }
  end

  def client_metadata(_), do: client_metadata(%{})

  @doc """
  Parses raw composer text into a slash command, user shell command, escaped
  slash prompt, or regular message.

  Returns:
  - `{:command, cmd_name, arg}` for known commands (including `"/"` -> `"/help"`)
  - `{:unknown_command, cmd_name}` for single-line unknown `/...` commands
  - `{:user_shell, command, :include_in_context | :exclude_from_context}` for single-line `!cmd` / `!!cmd`
  - `{:message, text}` for normal prompts (with `//...` unescaped to `/...`)
  """
  @spec parse_input(String.t()) ::
          {:command, String.t(), String.t()}
          | {:unknown_command, String.t()}
          | {:user_shell, String.t(), :include_in_context | :exclude_from_context}
          | {:message, String.t()}
  def parse_input(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        {:message, ""}

      String.starts_with?(trimmed, "//") ->
        {:message, String.replace_prefix(trimmed, "/", "")}

      String.starts_with?(trimmed, "/") and not String.contains?(trimmed, "\n") ->
        parse_slash_line(trimmed)

      String.starts_with?(trimmed, "!") and not String.contains?(trimmed, "\n") ->
        parse_shell_line(trimmed)

      true ->
        {:message, trimmed}
    end
  end

  def parse_input(_), do: {:message, ""}

  @doc """
  Returns matching slash commands for a prefix like `"/"` or `"/tr"` or fuzzy
  substring matches, prioritizing exact prefix matches.
  """
  @spec match_commands(String.t()) :: [map()]
  def match_commands(prefix) when is_binary(prefix) do
    q = String.downcase(String.trim(prefix))

    cond do
      q == "" or q == "/" ->
        @commands

      String.starts_with?(q, "/") ->
        {prefix_matches, other_matches} =
          @commands
          |> Enum.filter(fn cmd ->
            String.starts_with?(cmd.name, q) or
              String.contains?(cmd.name, String.trim_leading(q, "/"))
          end)
          |> Enum.split_with(&String.starts_with?(&1.name, q))

        prefix_matches ++ other_matches

      true ->
        []
    end
  end

  @doc """
  Computes static argument completions for commands with known finite/catalog
  arguments (`/thinking`, `/model`, `/attention`, `/archive`, `/fork`).
  """
  @spec complete_command_args(String.t(), String.t(), keyword()) :: [map()]
  def complete_command_args(cmd, arg_prefix, opts \\ [])
      when is_binary(cmd) and is_binary(arg_prefix) do
    q = String.downcase(arg_prefix)

    case String.downcase(cmd) do
      "/thinking" ->
        @thinking_levels
        |> Enum.filter(&String.starts_with?(&1, q))
        |> Enum.map(&%{value: &1, label: &1, description: "Reasoning effort"})

      "/attention" ->
        @attention_args
        |> Enum.filter(&String.starts_with?(&1, q))
        |> Enum.map(fn val ->
          desc = if val == "on", do: "Mark for attention", else: "Mark as read"
          %{value: val, label: val, description: desc}
        end)

      "/archive" ->
        @archive_args
        |> Enum.filter(&String.starts_with?(&1, q))
        |> Enum.map(fn val ->
          desc = if val == "force", do: "Stop work and archive", else: "Restore from archive"
          %{value: val, label: val, description: desc}
        end)

      "/fork" ->
        if String.starts_with?("cancel", q) do
          [%{value: "cancel", label: "cancel", description: "Cancel active fork-edit"}]
        else
          []
        end

      "/approval" ->
        @approval_args
        |> Enum.filter(&String.starts_with?(&1, q))
        |> Enum.map(fn val ->
          desc =
            if val == "never",
              do: "Run all tools without approval",
              else: "Require approval for mutating tools"

          %{value: val, label: val, description: desc}
        end)

      "/budget" ->
        @budget_args
        |> Enum.filter(&String.starts_with?(&1, q))
        |> Enum.map(fn val ->
          %{value: val, label: val, description: "Clear conversation run budget"}
        end)

      cmd when cmd in ["/approve", "/deny", "/abort"] ->
        approvals = Keyword.get(opts, :approvals, %{})

        approvals
        |> Map.values()
        |> Enum.map(fn rec ->
          tid = to_string(rec["task_id"] || "")
          name = rec["tool_name"] || "tool"
          %{value: tid, label: tid, description: "Pending approval: #{name}"}
        end)
        |> Enum.filter(fn item -> item.value != "" and String.starts_with?(item.value, q) end)
        |> Enum.sort_by(& &1.value)

      "/model" ->
        models = Keyword.get(opts, :models, [])

        {pref, contains} =
          models
          |> Enum.filter(fn m ->
            id = String.downcase(m.id || "")
            label = String.downcase(m[:label] || m[:name] || "")

            q == "" or String.starts_with?(id, q) or String.contains?(id, q) or
              String.contains?(label, q)
          end)
          |> Enum.split_with(&String.starts_with?(String.downcase(&1.id || ""), q))

        (pref ++ contains)
        |> Enum.take(30)
        |> Enum.map(fn m ->
          %{
            value: m.id,
            label: m.id,
            description: m[:label] || m[:name] || m[:provider] || ""
          }
        end)

      _ ->
        []
    end
  end

  @doc """
  Computes inline ghost suffix text for a typed input prefix against a top
  completion value. Returns `""` when the value does not extend `typed`.
  """
  @spec ghost_suffix(String.t(), String.t()) :: String.t()
  def ghost_suffix(typed, completion)
      when is_binary(typed) and is_binary(completion) do
    if typed != "" and String.starts_with?(String.downcase(completion), String.downcase(typed)) and
         String.length(completion) > String.length(typed) do
      String.slice(completion, String.length(typed)..-1//1)
    else
      ""
    end
  end

  def ghost_suffix(_, _), do: ""

  defdelegate resolve_cwd_input(raw, env_id, base_cwd, opts \\ []), to: PathCompletion
  defdelegate complete_directories(env_id, fallback_cwd, prefix, opts \\ []), to: PathCompletion
  defdelegate complete_paths(env_id, cwd, prefix, opts \\ []), to: PathCompletion
  defdelegate complete_session_files(session_id, query, opts \\ []), to: PathCompletion

  defp parse_slash_line("/") do
    {:command, "/help", ""}
  end

  defp parse_slash_line(line) do
    {cmd, arg} =
      case String.split(line, ~r/\s+/, parts: 2) do
        [c] -> {c, ""}
        [c, rest] -> {c, String.trim(rest)}
      end

    cmd_down = String.downcase(cmd)

    if MapSet.member?(@command_names, cmd_down) do
      {:command, cmd_down, arg}
    else
      {:unknown_command, cmd}
    end
  end

  defp parse_shell_line("!!" <> rest) do
    cmd = String.trim(rest)

    if cmd == "" do
      {:message, "!!"}
    else
      {:user_shell, cmd, :exclude_from_context}
    end
  end

  defp parse_shell_line("!" <> rest) do
    cmd = String.trim(rest)

    if cmd == "" do
      {:message, "!"}
    else
      {:user_shell, cmd, :include_in_context}
    end
  end
end
