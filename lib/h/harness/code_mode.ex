defmodule H.Harness.CodeMode do
  @moduledoc """
  Opt-in coding profile with explicit WASM preparation and durable effect plans.
  The legacy coding profile is unchanged. History remains in the authorization
  registry but is discovered through Code Mode rather than directly advertised.

  Every model request regenerates an authorized catalogue from host-owned
  `:code_mode_scope` (`%{capabilities: names, tools: runtime_name_to_module_map}`).
  Missing scope denies inventory, including legacy callers; agent documents and
  projected tool selections never supply module authority. `:code_mode_inline_budget`
  defaults to zero estimated tokens; `:code_mode_exposure` is `:on` or `:only`.
  These are runtime options, not client agent fields. Compaction receives a brief
  read-only inventory reminder rather than execution instructions.
  """
  @behaviour H.Harness

  @impl true
  def id, do: "code_mode"

  @impl true
  def descriptor do
    %{
      id: id(),
      name: "Code Mode",
      description:
        "Coding tools plus bounded JavaScript/WASM plans, discovery and reductions. Discovery needs no runner; execution requires the optional runner."
    }
  end

  def tools(opts \\ [])

  @impl true
  def tools(opts) do
    case Keyword.fetch(opts, :tools) do
      {:ok, explicit} -> explicit
      :error -> H.Harness.Coding.tools(opts) ++ [H.Tools.Code, H.Tools.Discover]
    end
  end

  def bootstrap_agent(env, overrides \\ %{}, opts \\ [])

  @impl true
  def bootstrap_agent(env, overrides, opts) do
    H.Harness.Coding.bootstrap_agent(env, overrides, Keyword.put(opts, :tools, tools(opts)))
  end

  @impl true
  def prepare_context(projection, opts) do
    scope = Keyword.get(opts, :code_mode_scope, %{capabilities: [], tools: %{}})

    execution_available =
      case projection do
        %{request: %{tools: tools}} when is_list(tools) ->
          Enum.any?(tools, &match?(%{name: "code"}, &1))

        _ ->
          false
      end

    opts =
      opts
      |> Keyword.put(:purpose, Map.get(projection, :purpose, :generation))
      |> Keyword.put(:execution_available, execution_available)

    {:ok, %{append_system: H.CodeMode.Prompt.render(scope, opts)}}
  end
end
