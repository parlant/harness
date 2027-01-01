defmodule H.Daemon.Instance do
  @moduledoc false
  use Supervisor

  def start_link(opts) do
    data_dir = opts |> Keyword.fetch!(:data_dir) |> Path.expand()

    opts =
      Keyword.merge(
        [
          registry: H.Registry,
          pubsub: H.PubSub,
          catalog: H.Catalog,
          catalog_table: :h_catalog,
          workspace_lease: H.WorkspaceLease,
          workbench: H.Workbench,
          runtime_sup: H.Session.RuntimeSupervisor,
          store_lock: H.StoreLock,
          auth_server: H.Auth,
          auth_table: :h_auth
        ],
        opts
      )
      |> Keyword.put(:data_dir, data_dir)
      |> Keyword.update(:auto_compaction, %{}, &H.Session.Compaction.validate_limits!/1)

    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Supervisor.init(
      [
        {H.StoreLock, data_dir: opts[:data_dir], name: opts[:store_lock]},
        {H.Auth, data_dir: opts[:data_dir], name: opts[:auth_server], table: opts[:auth_table]},
        {H.Catalog,
         data_dir: opts[:data_dir],
         name: opts[:catalog],
         table: opts[:catalog_table],
         pubsub: opts[:pubsub],
         registry: opts[:registry]},
        {H.Daemon.Runtime, opts}
      ],
      # Losing the instance/lock is a failed boot, not permission to reread
      # config and rebind already recorded identities in the same VM.
      strategy: :rest_for_one,
      max_restarts: 0
    )
  end
end
