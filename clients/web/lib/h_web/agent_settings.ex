defmodule HWeb.AgentSettings do
  @moduledoc "Shared state transitions for Agent settings and session-creation drafts."

  @thinking_levels ~w(off minimal low medium high xhigh)

  def thinking_levels, do: @thinking_levels

  def new_session_draft(env_id, cwd, harnesses, _models) do
    %{
      env_id: env_id,
      cwd: cwd,
      tab: "agent",
      fields: %{
        "harness_id" => first_harness_id(harnesses),
        "provider" => "",
        "model" => "",
        "thinking" => "",
        "session_id" => ""
      },
      agents: nil,
      error: nil
    }
  end

  def update_draft(draft, params, models) do
    fields = Map.merge(draft.fields, Map.take(params, Map.keys(draft.fields)))

    fields =
      if params["_target"] == ["provider"] do
        if fields["provider"] in [nil, ""] do
          Map.put(fields, "model", "")
        else
          provider_models = Enum.filter(models, &(&1.provider == fields["provider"]))

          Map.put(
            fields,
            "model",
            (List.first(provider_models) && List.first(provider_models).id) || ""
          )
        end
      else
        fields
      end

    %{draft | fields: fields, error: nil}
  end

  def models_for(models, provider), do: Enum.filter(models, &(&1.provider == provider))

  def provider_options(models) do
    models
    |> Enum.group_by(& &1.provider)
    |> Enum.map(fn {id, group} ->
      label = HWeb.ModelCatalog.provider(id, group).name
      {id, label}
    end)
    |> Enum.sort_by(&elem(&1, 1))
  end

  def create_params(draft) do
    model = non_empty(draft.fields["model"])
    thinking = non_empty(draft.fields["thinking"])

    agent =
      %{}
      |> maybe_put("model", model)
      |> maybe_put("thinking", thinking)
      |> then(&if(map_size(&1) == 0, do: nil, else: &1))

    %{"env_id" => draft.env_id, "cwd" => draft.cwd}
    |> maybe_put("harness_id", non_empty(draft.fields["harness_id"]))
    |> maybe_put("session_id", non_empty(draft.fields["session_id"]))
    |> maybe_put("agent", agent)
  end

  def load_agents(env_id, cwd) do
    case HWeb.Backend.read_workspace_agents(env_id, cwd) do
      {:ok, file} ->
        %{text: file.text, revision: file.revision, saved_text: file.text, error: nil}

      {:error, _reason} ->
        nil
    end
  end

  def load_codex_credits do
    case HWeb.Backend.discover_logins() do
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

  def toggle_codex_credits(codex_credits, allow_credits) when is_boolean(allow_credits) do
    case HWeb.Backend.set_codex_credits(%{"allow_credits" => allow_credits}) do
      {:ok, %{allow_credits: saved}} ->
        next = load_codex_credits() || codex_credits || %{}
        {:ok, Map.merge(next, %{allow_credits: saved, error: nil})}

      {:error, reason} ->
        base = codex_credits || %{allow_credits: not allow_credits, status_note: nil}
        {:error, Map.put(base, :error, format_error(reason))}
    end
  end

  def save_agents(%{revision: revision} = agents, env_id, cwd, text) do
    case HWeb.Backend.save_workspace_agents(env_id, cwd, revision, text) do
      {:ok, next_revision} ->
        {:ok, %{agents | text: text, saved_text: text, revision: next_revision, error: nil}}

      {:error, reason} ->
        {:error, %{agents | text: text, error: format_error(reason)}}
    end
  end

  defp first_harness_id(harnesses) do
    case Enum.find(harnesses, &((&1["id"] || &1[:id]) == "coding")) || List.first(harnesses) do
      nil -> "coding"
      harness -> harness["id"] || harness[:id] || "coding"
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
