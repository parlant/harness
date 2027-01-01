defmodule HWeb.SessionLive.Commands do
  @moduledoc """
  Command-envelope construction, slash-command execution, user-shell dispatch,
  session creation, task aborting, and tool-approval commands for `HWeb.SessionLive`.
  """

  use HWeb, :verified_routes

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [push_navigate: 2, push_patch: 2]

  alias HWeb.{
    AgentSettings,
    Backend,
    CatalogState,
    InboxFilter,
    PageTitle,
    PathCompletion,
    ReviewPath
  }

  alias HWeb.SessionLive.{Composer, State, TreeState, Workbench}

  @doc "Builds a version-1 command envelope for `socket.assigns.conversation_id`."
  @spec build_envelope(Phoenix.LiveView.Socket.t(), String.t(), map(), String.t() | nil) :: map()
  def build_envelope(socket, command, args, request_id) do
    build_envelope_for(socket.assigns.conversation_id, command, args, request_id)
  end

  @doc "Builds a version-1 command envelope for an explicit `conversation_id`."
  @spec build_envelope_for(String.t() | integer(), String.t(), map(), String.t() | nil) :: map()
  def build_envelope_for(conversation_id, command, args, request_id) when is_map(args) do
    cid_int = String.to_integer(normalize_cid(conversation_id))

    %{
      "version" => 1,
      "request_id" => State.non_empty(request_id) || generate_request_id(),
      "command" => command,
      "conversation_id" => cid_int,
      "args" => args
    }
  end

  @doc "Generates a fresh client command `request_id` (`\"hweb-...\"`)."
  @spec generate_request_id() :: String.t()
  def generate_request_id do
    "hweb-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
  end

  @doc "Normalizes a conversation ID value to a positive integer string (defaulting to `\"1\"`)."
  @spec normalize_cid(term()) :: String.t()
  def normalize_cid(nil), do: "1"
  def normalize_cid(""), do: "1"

  def normalize_cid(val) do
    case Integer.parse(to_string(val)) do
      {n, ""} when n > 0 -> Integer.to_string(n)
      _ -> "1"
    end
  end

  @doc "Parses a positive integer or `\"#N\"` string ID."
  @spec parse_pos_int(term()) :: {:ok, pos_integer()} | :error
  def parse_pos_int(val) when is_integer(val) and val > 0, do: {:ok, val}

  def parse_pos_int(val) when is_binary(val) do
    clean = val |> String.trim() |> String.trim_leading("#")

    case Integer.parse(clean) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  def parse_pos_int(_), do: :error

  @doc "Parses an `/attention [on|off]` argument, toggling current attention when empty."
  @spec parse_attention_target(String.t(), map()) :: {:ok, boolean()} | :error
  def parse_attention_target("", session),
    do: {:ok, not CatalogState.marked_for_attention?(session)}

  def parse_attention_target(v, _session) when v in ["on", "true", "yes", "1"], do: {:ok, true}
  def parse_attention_target(v, _session) when v in ["off", "false", "no", "0"], do: {:ok, false}
  def parse_attention_target(_v, _session), do: :error

  @doc "Creates a new session in the current session's workspace and navigates to it."
  @spec new_session(Phoenix.LiveView.Socket.t(), :keep_draft | :clear_draft) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def new_session(socket, draft_mode) when draft_mode in [:keep_draft, :clear_draft] do
    if not is_nil(socket.assigns.session) and not socket.assigns.cwd_missing? do
      session = socket.assigns.session

      case Backend.create_session(%{"env_id" => session.env_id, "cwd" => session.cwd}) do
        {:ok, %{session: new_session}} ->
          sid = new_session.session_id

          socket =
            if draft_mode == :clear_draft,
              do: Composer.clear_composer_and_draft(socket),
              else: socket

          dest =
            InboxFilter.session_path(
              sid,
              socket.assigns.inbox_filter,
              socket.assigns.from_inbox?
            )

          {:noreply,
           socket
           |> State.unsubscribe_current()
           |> push_navigate(to: dest)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    else
      {:noreply, assign(socket, :error_banner, "Session workspace unavailable.")}
    end
  end

  @doc "Executes a `!cmd` or `!!cmd` user shell command at the current transcript `cursor_seq`."
  @spec execute_user_shell(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          :include_in_context | :exclude_from_context,
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def execute_user_shell(socket, shell_cmd, context_mode, request_id)
      when context_mode in [:include_in_context, :exclude_from_context] do
    seq = socket.assigns.cursor_seq

    if is_nil(seq) do
      {:noreply,
       assign(
         socket,
         :error_banner,
         "Not synchronized; wait for snapshot before running shell command."
       )}
    else
      args = %{
        "command" => shell_cmd,
        "include_in_context" => context_mode == :include_in_context,
        "expected_seq" => seq
      }

      envelope = build_envelope(socket, "user_shell", args, request_id)

      case Backend.execute_command(socket.assigns.session_id, envelope) do
        {:ok, _receipt} ->
          {:noreply,
           socket
           |> assign(error_banner: nil, info_banner: nil)
           |> Composer.clear_composer_and_draft()}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    end
  end

  @doc "Aborts a specific task by positive integer ID."
  @spec abort_specific_task(Phoenix.LiveView.Socket.t(), term(), String.t() | nil, keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def abort_specific_task(socket, task_id_raw, request_id, opts \\ [])

  def abort_specific_task(socket, task_id_raw, request_id, opts) when is_list(opts) do
    case parse_pos_int(task_id_raw) do
      {:ok, task_id} ->
        envelope = build_envelope(socket, "abort", %{"task_id" => task_id}, request_id)

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, _receipt} ->
            socket = assign(socket, :error_banner, nil)

            socket =
              if Keyword.get(opts, :clear_composer?, false) do
                socket
                |> assign(:info_banner, "Abort requested for task ##{task_id}.")
                |> Composer.clear_composer_and_draft()
              else
                socket
              end

            {:noreply, socket}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      :error ->
        {:noreply, assign(socket, :error_banner, "Usage: /abort [<task_id>]")}
    end
  end

  @doc "Handles `/approve <task_id> [<reason>]` and `/deny <task_id> [<reason>]` slash commands."
  @spec handle_approval_slash_command(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_approval_slash_command(socket, decision, arg, request_id)
      when decision in ["allow", "deny"] do
    cmd_name = if decision == "allow", do: "/approve", else: "/deny"

    case String.split(String.trim(arg), ~r/\s+/, parts: 2) do
      [tid_str | rest] when tid_str != "" ->
        case parse_pos_int(tid_str) do
          {:ok, task_id} ->
            reason = rest |> List.first() |> State.non_empty()

            args =
              State.maybe_put(
                %{"task_id" => task_id, "decision" => decision},
                "reason",
                reason
              )

            envelope = build_envelope(socket, "approve_tool", args, request_id)

            case Backend.execute_command(socket.assigns.session_id, envelope) do
              {:ok, _receipt} ->
                verb = if decision == "allow", do: "Approved", else: "Denied"

                {:noreply,
                 socket
                 |> assign(error_banner: nil, info_banner: "#{verb} tool task ##{task_id}.")
                 |> Composer.clear_composer_and_draft()}

              {:error, err} ->
                {:noreply, assign(socket, :error_banner, State.format_error(err))}
            end

          :error ->
            {:noreply, assign(socket, :error_banner, "Usage: #{cmd_name} <task_id> [<reason>]")}
        end

      _ ->
        {:noreply, assign(socket, :error_banner, "Usage: #{cmd_name} <task_id> [<reason>]")}
    end
  end

  @doc "Dispatches a parsed slash command (`cmd`, `arg`) in `SessionLive`."
  @spec execute_slash_command(
          Phoenix.LiveView.Socket.t(),
          String.t(),
          String.t(),
          String.t() | nil
        ) :: {:noreply, Phoenix.LiveView.Socket.t()}
  def execute_slash_command(socket, "/help", _arg, _request_id) do
    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: nil)
     |> Composer.clear_composer_and_draft()
     |> open_utility_pane(:slash_help, %{})}
  end

  def execute_slash_command(socket, cmd, _arg, _request_id) when cmd in ["/tree", "/branches"] do
    %TreeState{} = tree = socket.assigns.tree

    {:noreply,
     socket
     |> assign(
       error_banner: nil,
       info_banner: nil,
       tree: %TreeState{tree | error: nil}
     )
     |> Composer.clear_composer_and_draft()
     |> open_utility_pane(:session_tree, %{filter: nil})}
  end

  def execute_slash_command(socket, "/conv", arg, _request_id) do
    clean = String.trim_leading(arg, "#")

    case Integer.parse(clean) do
      {n, ""} when n > 0 ->
        target_cid = Integer.to_string(n)

        socket =
          socket
          |> assign(error_banner: nil, info_banner: nil)
          |> Composer.clear_composer_and_draft()

        {:noreply, navigate_or_switch_conversation(socket, target_cid)}

      _ ->
        {:noreply, assign(socket, :error_banner, "Usage: /conv <id>")}
    end
  end

  def execute_slash_command(socket, "/branch", "", request_id) do
    case latest_visible_entry_id(socket) do
      nil ->
        {:noreply, assign(socket, :error_banner, "No visible entries to branch from.")}

      entry_id ->
        execute_slash_command(socket, "/branch", to_string(entry_id), request_id)
    end
  end

  def execute_slash_command(socket, "/branch", arg, request_id) do
    clean = String.trim_leading(arg, "#")

    case Integer.parse(clean) do
      {entry_id, ""} when entry_id > 0 ->
        envelope = build_envelope(socket, "fork", %{"at_entry_id" => entry_id}, request_id)

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, receipt} ->
            new_cid = to_string(Map.get(receipt, :conversation_id) || "")

            socket =
              socket
              |> assign(error_banner: nil, info_banner: nil)
              |> Composer.clear_composer_and_draft()
              |> State.refresh_detail()

            if new_cid != "" do
              {:noreply, navigate_or_switch_conversation(socket, new_cid)}
            else
              {:noreply, socket}
            end

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      _ ->
        {:noreply, assign(socket, :error_banner, "Usage: /branch [<entry_id>]")}
    end
  end

  def execute_slash_command(socket, "/fork", "", _request_id) do
    %TreeState{} = tree = socket.assigns.tree

    {:noreply,
     socket
     |> assign(
       error_banner: nil,
       info_banner: nil,
       tree: %TreeState{tree | filter: "user-only", error: nil}
     )
     |> Composer.clear_composer_and_draft()
     |> open_utility_pane(:session_tree, %{filter: "user-only"})}
  end

  def execute_slash_command(socket, "/fork", arg, _request_id) do
    if String.downcase(arg) == "cancel" do
      if socket.assigns.fork_edit do
        {:noreply, Composer.cancel_fork_edit(socket)}
      else
        {:noreply, assign(socket, :info_banner, "No active fork-edit to cancel.")}
      end
    else
      clean = String.trim_leading(arg, "#")

      case Integer.parse(clean) do
        {n, ""} when n > 0 ->
          {:noreply,
           Composer.begin_fork_edit(socket, Integer.to_string(n), socket.assigns.conversation_id)}

        _ ->
          {:noreply, assign(socket, :error_banner, "Usage: /fork [<user_entry_id> | cancel]")}
      end
    end
  end

  def execute_slash_command(socket, "/cwd", "", _request_id) do
    session = socket.assigns.session

    msg =
      if session do
        "Workspace: #{session.env_id}:#{session.cwd}"
      else
        "Workspace unavailable."
      end

    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: msg)
     |> Composer.clear_composer_and_draft()}
  end

  def execute_slash_command(socket, "/cwd", arg, _request_id) do
    session = socket.assigns.session
    env_id = if(session, do: session.env_id) || "host"
    base_cwd = if(session, do: session.cwd) || "/"

    case PathCompletion.resolve_cwd_input(arg, env_id, base_cwd) do
      {:ok, target_cwd} ->
        fork_params = %{
          "cwd" => target_cwd,
          "env_id" => env_id,
          "conversation_id" => socket.assigns.conversation_id
        }

        case Backend.fork_session(socket.assigns.session_id, fork_params) do
          {:ok, %{session: new_session}} ->
            new_sid = new_session.session_id

            {:noreply,
             socket
             |> Composer.clear_composer_and_draft()
             |> State.unsubscribe_current()
             |> push_navigate(to: InboxFilter.session_path(new_sid, socket.assigns.inbox_filter))}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def execute_slash_command(socket, "/new", _arg, _request_id),
    do: new_session(socket, :clear_draft)

  def execute_slash_command(socket, "/inbox", _arg, _request_id) do
    {:noreply,
     socket
     |> Composer.clear_composer_and_draft()
     |> State.unsubscribe_current()
     |> push_navigate(to: InboxFilter.inbox_path(socket.assigns.inbox_filter))}
  end

  def execute_slash_command(socket, "/workspaces", _arg, _request_id) do
    {:noreply,
     socket
     |> Composer.clear_composer_and_draft()
     |> State.unsubscribe_current()
     |> push_navigate(to: ~p"/workspaces")}
  end

  def execute_slash_command(socket, cmd, _arg, _request_id)
      when cmd in ["/resume", "/sessions"] do
    socket =
      socket
      |> assign(error_banner: nil, info_banner: nil)
      |> Composer.clear_composer_and_draft()

    if Map.get(socket.assigns, :embedded_pane?, false) and
         Workbench.notify_parent_utility_action(socket, {:workbench_open_inbox_pane}) do
      {:noreply, socket}
    else
      Workbench.handle_event(
        "wb_open_pane",
        %{"kind" => "inbox", "position" => "right", "ratio" => 0.72},
        socket
      )
    end
  end

  def execute_slash_command(socket, "/parent", _arg, _request_id) do
    case socket.assigns.session_parent do
      nil ->
        {:noreply,
         socket
         |> assign(error_banner: nil, info_banner: "This session has no parent session.")
         |> Composer.clear_composer_and_draft()}

      parent ->
        {:noreply,
         socket
         |> Composer.clear_composer_and_draft()
         |> State.unsubscribe_current()
         |> push_navigate(
           to: ~p"/sessions/#{parent.session_id}/conversations/#{parent.conversation_id}"
         )}
    end
  end

  def execute_slash_command(socket, cmd, file, _request_id) when cmd in ["/review", "/files"] do
    a = socket.assigns

    case file do
      "" ->
        socket =
          socket
          |> assign(error_banner: nil, info_banner: nil)
          |> Composer.clear_composer_and_draft()

        if Map.get(a, :embedded_pane?, false) and
             Workbench.notify_parent_utility_action(socket, {:workbench_open_review}) do
          {:noreply, socket}
        else
          Workbench.open_review_workbench(socket)
        end

      path ->
        if ReviewPath.valid?(path) do
          dest =
            InboxFilter.session_path(
              a.session_id,
              a.inbox_filter,
              a.from_inbox?,
              a.conversation_id,
              path
            )

          socket =
            socket
            |> assign(error_banner: nil, info_banner: nil)
            |> Composer.clear_composer_and_draft()

          if Map.get(a, :embedded_pane?, false) and
               Workbench.notify_parent_navigate(socket, :patch, dest) do
            {:noreply, socket}
          else
            {:noreply, push_patch(socket, to: dest)}
          end
        else
          {:noreply,
           assign(socket, error_banner: "Use a workspace-relative file path with /review.")}
        end
    end
  end

  def execute_slash_command(socket, "/model", "", _request_id) do
    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: nil)
     |> Composer.clear_composer_and_draft()
     |> open_utility_pane(:agent_settings, %{tab: "agent"})}
  end

  def execute_slash_command(socket, "/model", model_id, request_id) do
    envelope = build_envelope(socket, "configure", %{"model" => model_id}, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} ->
        {:noreply,
         socket
         |> assign(error_banner: nil, info_banner: "Model set to #{model_id}.")
         |> Composer.clear_composer_and_draft()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def execute_slash_command(socket, "/thinking", "", _request_id) do
    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: nil)
     |> Composer.clear_composer_and_draft()
     |> open_utility_pane(:agent_settings, %{tab: "agent"})}
  end

  def execute_slash_command(socket, "/thinking", arg, request_id) do
    level = String.downcase(arg)
    thinking_levels = AgentSettings.thinking_levels()

    if level in thinking_levels do
      envelope = build_envelope(socket, "configure", %{"thinking" => level}, request_id)

      case Backend.execute_command(socket.assigns.session_id, envelope) do
        {:ok, _receipt} ->
          {:noreply,
           socket
           |> assign(error_banner: nil, info_banner: "Reasoning effort set to #{level}.")
           |> Composer.clear_composer_and_draft()}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    else
      {:noreply,
       assign(
         socket,
         :error_banner,
         "Invalid thinking level #{arg}. Use: #{Enum.join(thinking_levels, ", ")}"
       )}
    end
  end

  def execute_slash_command(socket, "/compact", arg, request_id) do
    seq = socket.assigns.cursor_seq

    if is_nil(seq) do
      {:noreply,
       assign(socket, :error_banner, "Not synchronized; wait for snapshot before /compact.")}
    else
      args = State.maybe_put(%{"expected_seq" => seq}, "instructions", State.non_empty(arg))
      envelope = build_envelope(socket, "compact", args, request_id)

      case Backend.execute_command(socket.assigns.session_id, envelope) do
        {:ok, receipt} ->
          message =
            if Map.get(receipt, :status) == "queued",
              do: "Compaction queued; it will start after the current work.",
              else: "Compaction requested."

          {:noreply,
           socket
           |> assign(error_banner: nil, info_banner: message)
           |> Composer.clear_composer_and_draft()}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, State.format_error(reason))}
      end
    end
  end

  def execute_slash_command(socket, "/continue", _arg, request_id) do
    Composer.send_submit(socket, %{"type" => "continue"}, request_id, clear_composer?: true)
  end

  def execute_slash_command(socket, "/abort", "", request_id) do
    envelope = build_envelope(socket, "abort", %{}, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, _receipt} ->
        {:noreply,
         socket
         |> assign(error_banner: nil, info_banner: "Abort requested.")
         |> Composer.clear_composer_and_draft()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def execute_slash_command(socket, "/abort", arg, request_id) do
    abort_specific_task(socket, arg, request_id, clear_composer?: true)
  end

  def execute_slash_command(socket, "/harness", _arg, _request_id) do
    socket = State.refresh_extension_status(socket)

    harness_id =
      if(socket.assigns.session, do: socket.assigns.session.harness_id) || "coding"

    ext_summary = socket.assigns.extension_status_summary

    msg =
      if ext_summary != "" do
        "Harness: #{harness_id} · #{ext_summary}"
      else
        "Harness: #{harness_id}"
      end

    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: msg)
     |> Composer.clear_composer_and_draft()}
  end

  def execute_slash_command(socket, "/budget", "", _request_id) do
    budget = get_in(socket.assigns.agent, ["budget"])
    summary = AgentSettings.format_budget_summary(budget)

    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: "Budget: #{summary}")
     |> Composer.clear_composer_and_draft()}
  end

  def execute_slash_command(socket, "/budget", arg, request_id) do
    case AgentSettings.parse_budget_slash_arg(arg) do
      {:ok, budget} ->
        envelope = build_envelope(socket, "configure", %{"budget" => budget}, request_id)

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, _receipt} ->
            label =
              if is_nil(budget),
                do: "Budget cleared.",
                else: "Budget set: #{AgentSettings.format_budget_summary(budget)}."

            {:noreply,
             socket
             |> assign(error_banner: nil, info_banner: label)
             |> Composer.clear_composer_and_draft()}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def execute_slash_command(socket, "/approve", arg, request_id) do
    handle_approval_slash_command(socket, "allow", arg, request_id)
  end

  def execute_slash_command(socket, "/deny", arg, request_id) do
    handle_approval_slash_command(socket, "deny", arg, request_id)
  end

  def execute_slash_command(socket, "/approval", "", _request_id) do
    policy = get_in(socket.assigns.agent, ["approval_policy"]) || "never"

    {:noreply,
     socket
     |> assign(
       error_banner: nil,
       info_banner: "Approval policy: #{AgentSettings.format_approval_policy(policy)}"
     )
     |> Composer.clear_composer_and_draft()}
  end

  def execute_slash_command(socket, "/approval", arg, request_id) do
    case AgentSettings.parse_approval_policy(arg) do
      {:ok, policy} ->
        envelope = build_envelope(socket, "configure", %{"approval_policy" => policy}, request_id)

        case Backend.execute_command(socket.assigns.session_id, envelope) do
          {:ok, _receipt} ->
            {:noreply,
             socket
             |> assign(
               error_banner: nil,
               info_banner:
                 "Approval policy set to #{AgentSettings.format_approval_policy(policy)}."
             )
             |> Composer.clear_composer_and_draft()}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, State.format_error(reason))}
        end

      {:error, msg} ->
        {:noreply, assign(socket, :error_banner, msg)}
    end
  end

  def execute_slash_command(socket, "/stop", _arg, _request_id) do
    case Backend.stop_session(socket.assigns.session_id, %{}) do
      {:ok, %{session: updated}} ->
        normalized = CatalogState.normalize_session(updated)

        {:noreply,
         socket
         |> assign(
           session: normalized,
           error_banner: nil,
           info_banner: "Stopped active session work."
         )
         |> State.apply_session_to_catalog(normalized)
         |> Composer.clear_composer_and_draft()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def execute_slash_command(socket, "/dequeue", _arg, request_id) do
    case queued_submission_ids(socket.assigns.inbox) do
      [] ->
        {:noreply,
         socket
         |> assign(error_banner: nil, info_banner: "No queued prompts to withdraw.")
         |> Composer.clear_composer_and_draft()}

      ids ->
        withdraw_queued_prompts(socket, ids, request_id)
    end
  end

  def execute_slash_command(socket, "/name", "", _request_id) do
    title = PageTitle.session(socket.assigns.session, socket.assigns.session_id)

    {:noreply,
     socket
     |> assign(error_banner: nil, info_banner: "Session title: #{title}")
     |> Composer.clear_composer_and_draft()}
  end

  def execute_slash_command(socket, "/name", title, request_id) do
    # The transcript cursor is branch-local, not a session-wide rename guard.
    envelope = build_envelope(socket, "rename", %{"title" => title}, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, receipt} ->
        message =
          case receipt[:title] do
            nil -> "Session title cleared."
            title -> "Session renamed to \"#{title}\"."
          end

        {:noreply,
         socket
         |> State.refresh_detail()
         |> assign(error_banner: nil, info_banner: message)
         |> Composer.clear_composer_and_draft()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  def execute_slash_command(socket, "/attention", arg, _request_id) do
    session = socket.assigns.session

    if is_nil(session) or session.status == "archived" do
      {:noreply, assign(socket, :error_banner, "Archived sessions are read-only.")}
    else
      arg
      |> String.downcase()
      |> parse_attention_target(session)
      |> case do
        {:ok, bool} ->
          case Backend.triage_session(socket.assigns.session_id, %{"needs_attention" => bool}) do
            {:ok, %{session: updated}} ->
              normalized = CatalogState.normalize_session(updated)
              label = if bool, do: "marked for attention", else: "marked as read"

              {:noreply,
               socket
               |> assign(
                 session: normalized,
                 error_banner: nil,
                 info_banner: "Session #{label}."
               )
               |> State.apply_session_to_catalog(normalized)
               |> Composer.clear_composer_and_draft()}

            {:error, reason} ->
              {:noreply, assign(socket, :error_banner, State.format_error(reason))}
          end

        :error ->
          {:noreply, assign(socket, :error_banner, "Usage: /attention [on|off]")}
      end
    end
  end

  def execute_slash_command(socket, "/archive", arg, _request_id) do
    session = socket.assigns.session

    if is_nil(session) or session.status == "archived" do
      {:noreply, assign(socket, :error_banner, "Imported archives are read-only.")}
    else
      case String.downcase(arg) do
        v when v in ["off", "false", "unarchive", "restore"] ->
          unarchive_from_slash(socket)

        v when v in ["", "on", "true", "force", "stop"] ->
          archive_from_slash(socket, v in ["force", "stop"])

        _ ->
          {:noreply, assign(socket, :error_banner, "Usage: /archive [force|off]")}
      end
    end
  end

  def execute_slash_command(socket, "/steer", arg, request_id) do
    if arg == "" do
      {:noreply, assign(socket, :error_banner, "Usage: /steer <message>")}
    else
      Composer.submit_message(socket, arg, :steer, request_id)
    end
  end

  def execute_slash_command(socket, "/follow-up", arg, request_id) do
    if arg == "" do
      {:noreply, assign(socket, :error_banner, "Usage: /follow-up <message>")}
    else
      Composer.submit_message(socket, arg, :follow_up, request_id)
    end
  end

  @doc "Switches conversation in-place for embedded chat panes, or calls `push_patch/2` on primary `SessionLive`."
  @spec navigate_or_switch_conversation(Phoenix.LiveView.Socket.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def navigate_or_switch_conversation(socket, target_cid) when is_binary(target_cid) do
    if Map.get(socket.assigns, :embedded_pane?, false) do
      Workbench.notify_parent_update_chat_branch(
        socket,
        socket.assigns.embedded_pane_id,
        socket.assigns.session_id,
        target_cid
      )

      State.reset_for_conversation_switch(socket, target_cid)
    else
      push_patch(socket,
        to:
          InboxFilter.session_path(
            socket.assigns.session_id,
            socket.assigns.inbox_filter,
            socket.assigns.from_inbox?,
            target_cid
          )
      )
    end
  end

  defp open_utility_pane(%{assigns: %{embedded_pane?: true}} = socket, kind, opts) do
    pane_id = socket.assigns.embedded_pane_id
    sid = socket.assigns.session_id
    cid = socket.assigns.conversation_id

    if Workbench.notify_parent_utility_action(
         socket,
         {:workbench_open_utility, pane_id, sid, cid, kind, opts}
       ) do
      socket
    else
      fallback_open_embedded_panel(socket, kind, opts)
    end
  end

  defp open_utility_pane(socket, :slash_help, _opts) do
    Workbench.open_or_activate_pane(socket, %{"kind" => "slash_help", "position" => "tab"})
  end

  defp open_utility_pane(socket, :agent_settings, opts) do
    tab = Map.get(opts, :tab, "agent")

    socket
    |> State.hydrate_agent_modal(tab: tab)
    |> Workbench.open_or_activate_pane(%{"kind" => "agent_settings", "position" => "tab"})
  end

  defp open_utility_pane(socket, :session_tree, _opts) do
    socket
    |> State.load_session_tree()
    |> Workbench.open_or_activate_pane(%{"kind" => "session_tree", "position" => "tab"})
  end

  defp fallback_open_embedded_panel(socket, :slash_help, _opts),
    do: assign(socket, :embedded_panel, "slash_help")

  defp fallback_open_embedded_panel(socket, :agent_settings, opts),
    do:
      socket
      |> State.hydrate_agent_modal(tab: Map.get(opts, :tab, "agent"))
      |> assign(:embedded_panel, "agent_settings")

  defp fallback_open_embedded_panel(socket, :session_tree, _opts),
    do: socket |> State.load_session_tree() |> assign(:embedded_panel, "session_tree")

  defp latest_visible_entry_id(socket) do
    case Backend.scan_entries(
           socket.assigns.session_id,
           socket.assigns.conversation_id,
           %{"order" => "desc", "limit" => 1}
         ) do
      {:ok, %{items: [latest | _]}} -> latest.id
      _ -> nil
    end
  end

  defp queued_submission_ids(inbox) do
    Enum.flat_map(inbox, fn item ->
      case parse_pos_int(item["submission_id"]) do
        {:ok, id} -> [id]
        :error -> []
      end
    end)
  end

  defp withdraw_queued_prompts(socket, ids, request_id) do
    envelope = build_envelope(socket, "withdraw", %{"submission_ids" => ids}, request_id)

    case Backend.execute_command(socket.assigns.session_id, envelope) do
      {:ok, receipt} ->
        restored =
          receipt
          |> Map.get(:withdrawn, [])
          |> Enum.map(&Composer.extract_entry_plain_text(%{"content" => &1["content"]}))
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join("\n\n")

        socket =
          assign(socket,
            error_banner: nil,
            info_banner: "Withdrew #{length(ids)} queued prompt(s)."
          )

        next_socket =
          if restored != "",
            do: Composer.set_composer_draft(socket, restored, open_reply?: true),
            else: Composer.clear_composer_and_draft(socket)

        {:noreply, next_socket}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp unarchive_from_slash(socket) do
    case Backend.archive_session(socket.assigns.session_id, %{"archived" => false}) do
      {:ok, %{session: updated}} ->
        normalized = CatalogState.normalize_session(updated)

        {:noreply,
         socket
         |> assign(
           session: normalized,
           error_banner: nil,
           info_banner: "Session restored from archive."
         )
         |> State.apply_session_to_catalog(normalized)
         |> Composer.clear_composer_and_draft()}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end

  defp archive_from_slash(socket, stop?) do
    case Backend.archive_session(socket.assigns.session_id, %{
           "archived" => true,
           "stop" => stop?
         }) do
      {:ok, _} ->
        {:noreply,
         socket
         |> Composer.clear_composer_and_draft()
         |> State.unsubscribe_current()
         |> push_navigate(to: InboxFilter.inbox_path(socket.assigns.inbox_filter))}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, State.format_error(reason))}
    end
  end
end
