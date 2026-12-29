defmodule H.Session.Bootstrap do
  @moduledoc false

  alias H.Document

  @spec build_storage_opts(keyword(), String.t()) :: keyword()
  def build_storage_opts(opts, session_id) do
    storage_mod = Keyword.get(opts, :storage_mod, H.Storage.File)
    base_opts = Keyword.get(opts, :storage_opts, [])

    base_opts =
      if storage_mod == H.Storage.File and not Keyword.has_key?(base_opts, :dir) do
        data_dir = Keyword.fetch!(opts, :data_dir)
        Keyword.put(base_opts, :dir, Path.join([Path.expand(data_dir), "sessions", session_id]))
      else
        base_opts
      end

    base_opts = Keyword.put_new(base_opts, :session_id, session_id)

    case Keyword.get(opts, :cwd) do
      nil -> base_opts
      cwd -> Keyword.put(base_opts, :cwd, cwd)
    end
  end

  @spec build_docs_map(map(), map(), String.t()) :: map()
  def build_docs_map(conversations, raw_docs, default_model) do
    Enum.reduce(Map.keys(conversations), %{}, fn cid, acc ->
      conv_docs = %{
        "agent" =>
          Document.unwrap(Map.get(raw_docs, {:conversation, cid, "agent"}), "agent",
            default_model: default_model
          ),
        "live" => Document.unwrap(Map.get(raw_docs, {:conversation, cid, "live"}), "live"),
        "inbox" => Document.unwrap(Map.get(raw_docs, {:conversation, cid, "inbox"}), "inbox"),
        "usage" => Document.unwrap(Map.get(raw_docs, {:conversation, cid, "usage"}), "usage"),
        "summary" =>
          Document.unwrap(Map.get(raw_docs, {:conversation, cid, "summary"}), "summary")
      }

      Map.put(acc, cid, conv_docs)
    end)
  end

  @spec ensure_initial_docs_writes(map(), map(), map(), map() | nil, String.t()) ::
          {map(), [H.Storage.write()]}
  def ensure_initial_docs_writes(conversations, raw_docs, docs, initial_agent, default_model) do
    Enum.reduce(Map.keys(conversations), {docs, []}, fn cid, {acc_docs, acc_writes} ->
      writes_for_cid =
        Enum.flat_map(["agent", "live", "inbox", "usage"], fn kind ->
          addr = {:conversation, cid, kind}

          if Map.has_key?(raw_docs, addr) do
            []
          else
            val =
              if kind == "agent" and cid == 1 and is_map(initial_agent) do
                {updated_agent, _ops} =
                  Document.configure_agent(
                    Document.initial("agent", default_model: default_model),
                    initial_agent
                  )

                updated_agent
              else
                get_in(acc_docs, [cid, kind])
              end

            [{:put_doc, addr, Document.wrap(kind, val)}]
          end
        end)

      updated_conv_docs =
        if cid == 1 and is_map(initial_agent) and
             not Map.has_key?(raw_docs, {:conversation, 1, "agent"}) do
          {updated_agent, _} =
            Document.configure_agent(
              Document.initial("agent", default_model: default_model),
              initial_agent
            )

          put_in(acc_docs, [1, "agent"], updated_agent)
        else
          acc_docs
        end

      {updated_conv_docs, acc_writes ++ writes_for_cid}
    end)
  end

  @spec resolve_default_model(term(), module(), map()) :: String.t()
  def resolve_default_model(model, _provider_mod, _provider_config)
      when is_binary(model) and model != "" do
    model
  end

  def resolve_default_model(_nil, provider_mod, provider_config) do
    cond do
      function_exported?(provider_mod, :default_model, 1) ->
        provider_mod.default_model(provider_config)

      function_exported?(provider_mod, :list_models, 1) ->
        case provider_mod.list_models(provider_config) do
          [%{id: id} | _] when is_binary(id) -> id
          _ -> "openai:gpt-5.4"
        end

      true ->
        "openai:gpt-5.4"
    end
  end
end
