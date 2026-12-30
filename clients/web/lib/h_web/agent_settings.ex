defmodule HWeb.AgentSettings do
  @moduledoc """
  Shared state transitions, active profile projection, and pure approval-policy
  and run-budget parsers/formatters for Agent settings and session-creation drafts.
  """

  alias HWeb.AgentSettings.SessionDraft
  alias HWeb.{Backend, ModelCatalog}

  @thinking_levels ~w(off minimal low medium high xhigh)

  @type cwd_status :: :cwd_ok | :cwd_missing

  @doc "Returns the supported reasoning/thinking effort levels."
  @spec thinking_levels() :: [String.t()]
  def thinking_levels, do: @thinking_levels

  @doc "Converts a boolean `cwd_missing?` flag into an explicit `:cwd_ok | :cwd_missing` status."
  @spec cwd_status(boolean()) :: cwd_status()
  def cwd_status(true), do: :cwd_missing
  def cwd_status(_), do: :cwd_ok

  @doc "Builds an initial `%SessionDraft{}` for `{env_id, cwd}`."
  @spec new_session_draft(String.t(), String.t(), [map()], [map()], keyword()) :: SessionDraft.t()
  def new_session_draft(env_id, cwd, harnesses, models, opts \\ [])

  def new_session_draft(env_id, cwd, harnesses, _models, opts) do
    fields = %{
      "harness_id" => first_harness_id(harnesses),
      "provider" => "",
      "model" => "",
      "thinking" => "",
      "session_id" => ""
    }

    load_io? = Keyword.get(opts, :load_io?, false)

    %SessionDraft{
      env_id: env_id,
      cwd: cwd,
      fields: fields,
      form: Phoenix.Component.to_form(fields),
      agents: if(load_io?, do: load_agents(env_id, cwd)),
      codex_credits: if(load_io?, do: load_codex_credits())
    }
  end

  @doc "Applies form field changes to a session-creation draft, resetting model on provider change."
  @spec update_draft(SessionDraft.t(), map(), [map()]) :: SessionDraft.t()
  def update_draft(%SessionDraft{} = draft, params, models) do
    fields = Map.merge(draft.fields, Map.take(params, Map.keys(draft.fields)))

    fields =
      if params["_target"] == ["provider"] do
        reset_draft_provider_model(fields, models)
      else
        fields
      end

    %SessionDraft{
      draft
      | fields: fields,
        form: Phoenix.Component.to_form(fields),
        error: nil
    }
  end

  @doc "Switches the active tab on `%SessionDraft{}`, lazily loading `AGENTS.md` when needed."
  @spec select_draft_tab(SessionDraft.t(), String.t()) :: SessionDraft.t()
  def select_draft_tab(%SessionDraft{} = draft, tab)
      when tab in ["agent", "agents"] do
    agents =
      if tab == "agents" and is_nil(draft.agents) do
        load_agents(draft.env_id, draft.cwd)
      else
        draft.agents
      end

    %SessionDraft{draft | tab: tab, agents: agents}
  end

  def select_draft_tab(%SessionDraft{} = draft, _tab), do: draft

  @doc "Updates unsaved `AGENTS.md` text inside `%SessionDraft{}`."
  @spec edit_draft_agents(SessionDraft.t(), String.t()) :: SessionDraft.t()
  def edit_draft_agents(%SessionDraft{agents: %{} = agents} = draft, text)
      when is_binary(text) do
    %SessionDraft{draft | agents: %{agents | text: text, error: nil}}
  end

  def edit_draft_agents(%SessionDraft{} = draft, _text), do: draft

  @doc "Persists `AGENTS.md` changes for `%SessionDraft{}`."
  @spec save_draft_agents(SessionDraft.t(), String.t()) :: SessionDraft.t()
  def save_draft_agents(%SessionDraft{agents: %{} = agents} = draft, text)
      when is_binary(text) do
    case save_agents(agents, draft.env_id, draft.cwd, text) do
      {:ok, next} -> %SessionDraft{draft | agents: next}
      {:error, next} -> %SessionDraft{draft | agents: next}
    end
  end

  def save_draft_agents(%SessionDraft{} = draft, _text), do: draft

  @doc "Toggles `openai_codex` workspace credits on `%SessionDraft{}` and returns `{next_draft, refreshed_models_or_nil}`."
  @spec toggle_draft_codex_credits(SessionDraft.t(), boolean()) ::
          {SessionDraft.t(), [map()] | nil}
  def toggle_draft_codex_credits(%SessionDraft{} = draft, allow_credits)
      when is_boolean(allow_credits) do
    case toggle_codex_credits(draft.codex_credits, allow_credits) do
      {:ok, next} ->
        {%SessionDraft{draft | codex_credits: next}, Backend.list_models()}

      {:error, next} ->
        {%SessionDraft{draft | codex_credits: next}, nil}
    end
  end

  @doc " Sets an error message on `%SessionDraft{}`."
  @spec put_draft_error(SessionDraft.t(), String.t()) :: SessionDraft.t()
  def put_draft_error(%SessionDraft{} = draft, message) when is_binary(message) do
    %SessionDraft{draft | error: message}
  end

  @doc "Filters `models` belonging to `provider`."
  @spec models_for([map()], String.t()) :: [map()]
  def models_for(models, provider), do: Enum.filter(models, &(&1.provider == provider))

  @doc "Builds sorted `{provider_id, label}` select options from `models`."
  @spec provider_options([map()]) :: [{String.t(), String.t()}]
  def provider_options(models) do
    models
    |> Enum.group_by(& &1.provider)
    |> Enum.map(fn {id, group} ->
      label = ModelCatalog.provider(id, group).name
      {id, label}
    end)
    |> Enum.sort_by(&elem(&1, 1))
  end

  @doc "Converts a session-creation draft into `Backend.create_session/1` parameters."
  @spec create_params(map()) :: map()
  def create_params(draft) do
    model = non_empty(draft.fields["model"])
    thinking = non_empty(draft.fields["thinking"])

    agent =
      %{}
      |> maybe_put("model", model)
      |> maybe_put("thinking", thinking)
      |> non_empty_map()

    %{"env_id" => draft.env_id, "cwd" => draft.cwd}
    |> maybe_put("harness_id", non_empty(draft.fields["harness_id"]))
    |> maybe_put("session_id", non_empty(draft.fields["session_id"]))
    |> maybe_put("agent", agent)
  end

  @doc "Loads `AGENTS.md` text and revision for `{env_id, cwd}`, or returns `nil` when absent."
  @spec load_agents(String.t(), String.t()) :: map() | nil
  def load_agents(env_id, cwd) do
    case Backend.read_workspace_agents(env_id, cwd) do
      {:ok, file} ->
        %{text: file.text, revision: file.revision, saved_text: file.text, error: nil}

      {:error, _reason} ->
        nil
    end
  end

  @doc "Loads current `openai_codex` workspace-credits toggle state, or `nil` when unavailable."
  @spec load_codex_credits() :: map() | nil
  def load_codex_credits do
    case Backend.discover_logins() do
      {:ok, %{providers: providers}} ->
        case Enum.find(providers, &(&1.id == "openai_codex")) do
          nil ->
            nil

          provider ->
            %{
              allow_credits: Map.get(provider, :allow_credits, false) == true,
              status_note: provider[:status_note],
              error: nil
            }
        end

      _ ->
        nil
    end
  end

  @doc "Updates `openai_codex` `allow_credits` via `Backend.set_codex_credits/1`."
  @spec toggle_codex_credits(map() | nil, boolean()) :: {:ok, map()} | {:error, map()}
  def toggle_codex_credits(codex_credits, allow_credits) when is_boolean(allow_credits) do
    case Backend.set_codex_credits(%{"allow_credits" => allow_credits}) do
      {:ok, %{allow_credits: saved}} ->
        next = load_codex_credits() || codex_credits || %{}
        {:ok, Map.merge(next, %{allow_credits: saved, error: nil})}

      {:error, reason} ->
        base = codex_credits || %{allow_credits: not allow_credits, status_note: nil}
        {:error, Map.put(base, :error, format_error(reason))}
    end
  end

  @doc "Saves edited `AGENTS.md` text with optimistic revision checking."
  @spec save_agents(map(), String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, map()}
  def save_agents(%{revision: revision} = agents, env_id, cwd, text) do
    case Backend.save_workspace_agents(env_id, cwd, revision, text) do
      {:ok, next_revision} ->
        {:ok, %{agents | text: text, saved_text: text, revision: next_revision, error: nil}}

      {:error, reason} ->
        {:error, %{agents | text: text, error: format_error(reason)}}
    end
  end

  @doc """
  Projects the active conversation agent profile (`model_label`, `provider_label`,
  `thinking_label`, filtered models) when the session is live and `:cwd_ok`.
  Returns `nil` for imported archives or `:cwd_missing` sessions.
  """
  @spec profile(map() | nil, cwd_status(), map(), String.t() | nil, map()) :: map() | nil
  def profile(session, :cwd_ok, groups, provider_filter, agent) when is_map(session) do
    if session.status != "archived" and Map.get(session, :cwd_exists, true) do
      active_id = agent["model"]
      active_provider = model_provider(groups, active_id)
      provider = provider_filter || active_provider
      active = Enum.find(groups[active_provider] || [], &(&1.id == active_id))
      thinking = agent["thinking"] || "medium"
      model_label = (active && active.name) || active_id || "Choose model"

      provider_label =
        if active, do: provider_label(active_provider, [active]), else: "No registered provider"

      %{
        label: "#{model_label} · #{thinking_label(thinking)} reasoning",
        model_label: model_label,
        provider_label: provider_label,
        provider: provider,
        models: groups[provider] || [],
        current_visible?: not is_nil(active) and active_provider == provider,
        unavailable_reason: active && active[:unavailable_reason],
        thinking: thinking,
        thinking_label: thinking_label(thinking)
      }
    end
  end

  def profile(_session, _cwd_status, _groups, _provider_filter, _agent), do: nil

  @doc "Resolves the provider ID for `model_id` within `groups`, falling back to the first group key."
  @spec model_provider(map(), String.t() | nil) :: String.t() | nil
  def model_provider(groups, id) when is_map(groups) do
    Enum.find_value(groups, fn {provider, models} ->
      if Enum.any?(models, &(&1.id == id)), do: provider
    end) ||
      case id do
        model when is_binary(model) ->
          [provider | _] = String.split(model, [":", "/"], parts: 2)
          if is_map_key(groups, provider), do: provider

        _ ->
          nil
      end || groups |> Map.keys() |> Enum.min(fn -> nil end)
  end

  @doc "Formats a human-readable provider label from `provider` and its model list."
  @spec provider_label(String.t() | nil, [map()]) :: String.t() | nil
  def provider_label(provider, [model | _]) do
    model[:provider_name] || known_provider_label(provider)
  end

  def provider_label(provider, _models), do: known_provider_label(provider)

  @doc "Formats a human-readable reasoning effort label."
  @spec thinking_label(String.t()) :: String.t()
  def thinking_label("xhigh"), do: "Extra high"
  def thinking_label(level) when is_binary(level), do: String.capitalize(level)

  @doc "Parses an approval policy input (`\"never\"`, `\"mutating\"`, `\"tools=t1,t2\"`, or tool list)."
  @spec parse_approval_policy(term()) :: {:ok, String.t() | [String.t()]} | {:error, String.t()}
  def parse_approval_policy(raw) when is_list(raw) do
    tools =
      raw |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    if tools == [],
      do: {:error, "Usage: /approval [never|mutating|tools=t1,t2]"},
      else: {:ok, tools}
  end

  def parse_approval_policy(raw) when is_binary(raw) do
    trimmed = String.trim(raw)
    lower = String.downcase(trimmed)

    cond do
      lower in ["never", "mutating"] ->
        {:ok, lower}

      String.starts_with?(lower, "tools=") ->
        parse_approval_tool_list(String.slice(trimmed, 6..-1//1))

      String.contains?(trimmed, ",") ->
        parse_approval_tool_list(trimmed)

      true ->
        {:error, "Usage: /approval [never|mutating|tools=t1,t2]"}
    end
  end

  def parse_approval_policy(_), do: {:error, "Usage: /approval [never|mutating|tools=t1,t2]"}

  @doc "Parses `/budget [turns=N] [cost=USD] [ms=N] | clear` slash arguments."
  @spec parse_budget_slash_arg(String.t()) :: {:ok, map() | nil} | {:error, String.t()}
  def parse_budget_slash_arg(arg) when is_binary(arg) do
    trimmed = String.trim(arg)

    if String.downcase(trimmed) == "clear" do
      {:ok, nil}
    else
      trimmed
      |> String.split(~r/\s+/, trim: true)
      |> Enum.reduce_while({:ok, %{}}, fn token, {:ok, acc} ->
        case String.split(token, "=", parts: 2) do
          [k, v] ->
            parse_budget_token(acc, String.downcase(k), v)

          _ ->
            {:halt, {:error, "Usage: /budget [turns=N] [cost=USD] [ms=N] | clear"}}
        end
      end)
      |> case do
        {:ok, map} when map_size(map) == 0 ->
          {:error, "Usage: /budget [turns=N] [cost=USD] [ms=N] | clear"}

        other ->
          other
      end
    end
  end

  @doc "Parses form parameters for configuring or clearing a conversation run budget."
  @spec parse_or_clear_budget_params(map()) :: {:ok, map() | nil} | {:error, String.t()}
  def parse_or_clear_budget_params(%{"clear" => clear}) when clear in [true, "true", "1"],
    do: {:ok, nil}

  def parse_or_clear_budget_params(params) when is_map(params), do: parse_budget_params(params)

  @doc "Formats an approval policy (`\"never\"`, `\"mutating\"`, or tool list) for display."
  @spec format_approval_policy(term()) :: String.t()
  def format_approval_policy(tools) when is_list(tools), do: Enum.join(tools, ", ")
  def format_approval_policy(other) when is_binary(other), do: other
  def format_approval_policy(_), do: "never"

  @doc "Formats a conversation run-budget map into a compact summary string."
  @spec format_budget_summary(term()) :: String.t()
  def format_budget_summary(budget) when is_map(budget) and map_size(budget) > 0 do
    parts =
      []
      |> maybe_prepend_budget_part(budget["max_elapsed_ms"], &"ms=#{&1}")
      |> maybe_prepend_budget_part(budget["max_cost_usd"], &"cost=$#{&1}")
      |> maybe_prepend_budget_part(budget["max_turns"], &"turns=#{&1}")

    if parts == [], do: "none", else: Enum.join(parts, ", ")
  end

  def format_budget_summary(_), do: "none"

  defp known_provider_label("openai"), do: "OpenAI"
  defp known_provider_label("openai_codex"), do: "OpenAI Codex"
  defp known_provider_label("anthropic"), do: "Anthropic"
  defp known_provider_label("google"), do: "Google AI"
  defp known_provider_label("google_vertex"), do: "Google Vertex AI"
  defp known_provider_label("deepseek"), do: "DeepSeek"
  defp known_provider_label("openrouter"), do: "OpenRouter"
  defp known_provider_label(id), do: id

  defp reset_draft_provider_model(fields, models) do
    if fields["provider"] in [nil, ""] do
      Map.put(fields, "model", "")
    else
      default_model_id =
        case Enum.find(models, &(&1.provider == fields["provider"])) do
          %{id: id} -> id
          nil -> ""
        end

      Map.put(fields, "model", default_model_id)
    end
  end

  defp non_empty_map(map) when map_size(map) == 0, do: nil
  defp non_empty_map(map), do: map

  defp parse_approval_tool_list(raw) do
    tools =
      raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if tools == [] do
      {:error, "Usage: /approval [never|mutating|tools=t1,t2]"}
    else
      {:ok, tools}
    end
  end

  defp parse_budget_token(acc, turns_key, raw_int) when turns_key in ["turns", "max_turns"] do
    case parse_pos_int(raw_int) do
      {:ok, n} -> {:cont, {:ok, Map.put(acc, "max_turns", n)}}
      :error -> {:halt, {:error, "Invalid turns value: #{raw_int}"}}
    end
  end

  defp parse_budget_token(acc, ms_key, raw_int) when ms_key in ["ms", "max_elapsed_ms"] do
    case parse_pos_int(raw_int) do
      {:ok, n} -> {:cont, {:ok, Map.put(acc, "max_elapsed_ms", n)}}
      :error -> {:halt, {:error, "Invalid ms value: #{raw_int}"}}
    end
  end

  defp parse_budget_token(acc, cost_key, raw_float) when cost_key in ["cost", "max_cost_usd"] do
    case parse_pos_float(raw_float) do
      {:ok, f} -> {:cont, {:ok, Map.put(acc, "max_cost_usd", f)}}
      :error -> {:halt, {:error, "Invalid cost value: #{raw_float}"}}
    end
  end

  defp parse_budget_token(_acc, _key, _val) do
    {:halt, {:error, "Usage: /budget [turns=N] [cost=USD] [ms=N] | clear"}}
  end

  defp parse_budget_params(params) do
    turns_raw = non_empty(params["max_turns"] || params["turns"])
    cost_raw = non_empty(params["max_cost_usd"] || params["cost"])
    ms_raw = non_empty(params["max_elapsed_ms"] || params["ms"])

    with {:ok, m1} <- maybe_parse_pos_int_field(%{}, "max_turns", turns_raw),
         {:ok, m2} <- maybe_parse_pos_float_field(m1, "max_cost_usd", cost_raw),
         {:ok, m3} <- maybe_parse_pos_int_field(m2, "max_elapsed_ms", ms_raw) do
      if map_size(m3) == 0, do: {:ok, nil}, else: {:ok, m3}
    end
  end

  defp maybe_parse_pos_int_field(acc, _key, nil), do: {:ok, acc}

  defp maybe_parse_pos_int_field(acc, key, raw) do
    case parse_pos_int(raw) do
      {:ok, n} -> {:ok, Map.put(acc, key, n)}
      :error -> {:error, "Invalid #{key}: #{raw}"}
    end
  end

  defp maybe_parse_pos_float_field(acc, _key, nil), do: {:ok, acc}

  defp maybe_parse_pos_float_field(acc, key, raw) do
    case parse_pos_float(raw) do
      {:ok, f} -> {:ok, Map.put(acc, key, f)}
      :error -> {:error, "Invalid #{key}: #{raw}"}
    end
  end

  defp parse_pos_int(val) when is_integer(val) and val > 0, do: {:ok, val}

  defp parse_pos_int(val) when is_binary(val) do
    clean = val |> String.trim() |> String.trim_leading("#")

    case Integer.parse(clean) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_pos_int(_), do: :error

  defp parse_pos_float(val) when is_number(val) and val > 0, do: {:ok, val * 1.0}

  defp parse_pos_float(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {f, ""} when f > 0 -> {:ok, f}
      _ -> :error
    end
  end

  defp parse_pos_float(_), do: :error

  defp maybe_prepend_budget_part(acc, nil, _fmt), do: acc
  defp maybe_prepend_budget_part(acc, false, _fmt), do: acc
  defp maybe_prepend_budget_part(acc, val, fmt), do: [fmt.(val) | acc]

  defp first_harness_id(harnesses) do
    case Enum.find(harnesses, &(&1.id == "coding")) || List.first(harnesses) do
      nil -> "coding"
      harness -> harness.id || "coding"
    end
  end

  defp non_empty(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp format_error(:file_changed),
    do: "AGENTS.md changed on disk. Close and reopen settings before saving."

  defp format_error(:workspace_busy), do: "The workspace is busy. Try saving again shortly."
  defp format_error(:workspace_unavailable), do: "Workspace unavailable."
  defp format_error({:bad_request, message}), do: message
  defp format_error(other), do: inspect(other)
end
