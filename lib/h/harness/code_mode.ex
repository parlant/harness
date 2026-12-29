defmodule H.Harness.CodeMode do
  @moduledoc """
  Opt-in coding profile with explicit WASM preparation and durable effect plans.
  The legacy coding profile is unchanged. History remains in the authorization
  registry but is discovered through Code Mode rather than directly advertised.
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
        "Coding tools plus bounded JavaScript/WASM plans, discovery and reductions. Requires the optional runner."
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
  def prepare_context(_projection, _opts) do
    {:ok,
     %{
       append_system: """
       Code Mode uses explicit prepare → execute → reduce, not live tool calls from JavaScript.
       Use direct read/write/edit/bash for single actions. Use discover to find authorized
       function contracts, then code for varying composition. h.call(name, args, label)
       and h.fs.read/write/edit, h.exec.bash, h.history.search, h.agents.wait,
       h.signals.wait construct descriptors only. Return h.plan(operations,
       {on_error: 'stop', reduce: 'return results;'}) to execute up to 64 operations
       sequentially through normal approvals and leases. Source is a JS async function
       body with input; reducer receives input and results. No Node, network, filesystem,
       package imports or ambient session data exist inside JS. Host read/bash capabilities
       retain the selected execution environment's authority; WASM does not confine them.
       History search is discovered as history.search. Example:
       return h.plan(input.queries.map(q => h.call('history.search', {query:q,limit:5},q)),
         {reduce:'return results.map(r => ({label:r.label, content:r.content}));'});
       Results reference committed evidence; truncated evidence is incomplete. A per-file
       audit needs an explicit manifest and rubric; a report is not proof of semantic
       completeness. Interrupted source is never automatically restarted.
       """
     }}
  end
end
