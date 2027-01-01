defmodule H.Daemon.Runtime do
  @moduledoc false
  use Supervisor

  def start_link(opts) do
    with {:ok, opts, ext_state} <- H.Extensions.load_state(opts),
         {:ok, opts} <- H.Provider.Compatible.load(opts),
         {:ok, opts, account_children} <- H.Accounts.boot(opts) do
      Supervisor.start_link(
        __MODULE__,
        {opts, ext_state, account_children}
      )
    end
  end

  @doc false
  def publish_manifest(opts, socket) do
    urls = Enum.map(http_endpoints(opts), &elem(&1, 1))
    H.write_daemon_manifest!(opts[:data_dir], urls, socket)
    :ignore
  end

  def http_endpoints(opts) do
    if opts[:http_port] do
      opts[:bind_addresses]
      |> Kernel.||([{127, 0, 0, 1}])
      |> Enum.with_index()
      |> Enum.map(fn {_, index} ->
        {:ok, {ip, port}} = ThousandIsland.listener_info(http_listener(index))
        {port, "http://#{:inet.ntoa(ip)}:#{port}"}
      end)
    else
      []
    end
  end

  @impl true
  def init({opts, ext_state, account_children}) do
    table = :ets.new(:h_daemon_admission, [:set, :public, read_concurrency: true])

    :ets.insert(table, [
      {:open, true},
      {:draining, false},
      {:managed, is_pid(opts[:shutdown_owner])}
    ])

    opts = Keyword.put(opts, :maintenance_table, table)
    extensions_sup = Keyword.get(opts, :extensions_sup, H.Extensions.Supervisor)
    observers_server = Keyword.get(opts, :observers_server, H.Extensions.Observers)
    daemon_task_sup = Keyword.get(opts, :daemon_task_sup, H.Daemon.TaskSupervisor)
    workbench_server = Keyword.get(opts, :workbench, H.Workbench)

    opts =
      opts
      |> Keyword.put(:extensions_sup, extensions_sup)
      |> Keyword.put(:observers_server, observers_server)
      |> Keyword.put(:daemon_task_sup, daemon_task_sup)
      |> Keyword.put(:workbench, workbench_server)

    {opts, model_services} =
      if Keyword.get(opts, :provider, H.Provider.ReqLLM) == H.Provider.ReqLLM do
        opts = Keyword.put(opts, :model_discovery, H.Provider.ModelDiscovery)

        child =
          {H.Provider.ModelDiscovery,
           data_dir: opts[:data_dir],
           auto: Keyword.get(opts, :discover_models, false),
           task_sup: daemon_task_sup,
           provider_config: H.Daemon.provider_config(opts)}

        {opts, [child]}
      else
        {opts, []}
      end

    router = [
      auth_server: opts[:auth_server],
      auth_table: opts[:auth_table],
      daemon_opts: opts,
      use_live_instance_options: true,
      port: opts[:http_port]
    ]

    socket = if opts[:api_socket], do: H.api_socket_path(opts[:data_dir])

    tcp =
      if port = opts[:http_port] do
        for {ip, index} <- Enum.with_index(opts[:bind_addresses] || [{127, 0, 0, 1}]) do
          name = http_listener(index)

          Supervisor.child_spec(
            {Bandit,
             plug: {H.HTTP.Router, Keyword.put(router, :bind_address, ip)},
             ip: ip,
             port: port,
             thousand_island_options: [
               shutdown_timeout: 2_000,
               supervisor_options: [name: name]
             ]},
            id: name
          )
        end
      else
        []
      end

    unix = if socket, do: [{H.HTTP.UnixListener, {socket, router}}], else: []

    account_services =
      if account_children == [] do
        []
      else
        injected_account_children =
          Enum.map(account_children, fn
            {H.Accounts, acc_opts} ->
              {H.Accounts, Keyword.put_new(acc_opts, :task_sup, daemon_task_sup)}

            other ->
              other
          end)

        [
          %{
            id: :account_services,
            start:
              {Supervisor, :start_link, [injected_account_children, [strategy: :one_for_one]]},
            type: :supervisor
          }
        ]
      end

    extension_children =
      if ext_state.observers != [] do
        [
          {H.Extensions.Observers, name: observers_server, observers: ext_state.observers}
          | ext_state.children
        ]
      else
        ext_state.children
      end

    extension_supervisor = %{
      id: :extension_services,
      start:
        {Supervisor, :start_link,
         [extension_children, [strategy: :one_for_one, name: extensions_sup]]},
      type: :supervisor
    }

    Supervisor.init(
      [{Task.Supervisor, name: daemon_task_sup}] ++
        account_services ++
        [
          extension_supervisor,
          {Registry, keys: :unique, name: opts[:registry]},
          Supervisor.child_spec({Registry, keys: :duplicate, name: opts[:pubsub]}, id: :pubsub),
          {H.WorkspaceLease, name: opts[:workspace_lease]},
          {H.Workbench,
           [name: workbench_server, data_dir: opts[:data_dir], pubsub: opts[:pubsub]]},
          {H.CodeMode.Admission, []},
          {H.Daemon.WorkspaceScan, [task_sup: daemon_task_sup]},
          {DynamicSupervisor, strategy: :one_for_one, name: opts[:runtime_sup]},
          {H.Daemon.Boot, %{opts: opts, ext_state: ext_state}}
        ] ++
        tcp ++
        unix ++
        [
          %{
            id: :daemon_manifest,
            start: {__MODULE__, :publish_manifest, [opts, socket]}
          }
        ] ++ model_services,
      strategy: :rest_for_one
    )
  end

  defp http_listener(0), do: H.Daemon.HTTP
  defp http_listener(index), do: {:global, {H.Daemon.HTTP, index}}
end
