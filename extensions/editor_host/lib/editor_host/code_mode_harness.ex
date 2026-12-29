defmodule Extensions.EditorHost.CodeModeHarness do
  @moduledoc """
  Opt-in Code Mode profile (`id: "editor_code_mode"`) adding the installed
  `editor.buffer_summary` contract to the standard Code Mode tools.

  Discovery does not pair a live host or grant execution authority. Buffer
  summaries still require a paired host and an explicit revision precondition.
  """

  @behaviour H.Harness

  alias Extensions.EditorHost.BufferSummaryTool
  alias H.Harness.CodeMode

  @impl H.Harness
  def id, do: "editor_code_mode"

  @impl H.Harness
  def descriptor do
    %{
      id: id(),
      name: "Editor Code Mode",
      description:
        "Code Mode with live editor buffer summaries. Live JavaScript calls require the optional runner; summaries require a paired editor host."
    }
  end

  @impl H.Harness
  def tools(opts \\ []) do
    case Keyword.fetch(opts, :tools) do
      {:ok, explicit} -> explicit
      :error -> CodeMode.tools(opts) ++ [BufferSummaryTool]
    end
  end

  @impl H.Harness
  def bootstrap_agent(env, overrides \\ %{}, opts \\ [])
      when is_map(overrides) and is_list(opts) do
    CodeMode.bootstrap_agent(env, overrides, Keyword.put(opts, :tools, tools(opts)))
  end

  @impl H.Harness
  def prepare_context(projection, opts), do: CodeMode.prepare_context(projection, opts)
end
