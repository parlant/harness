defmodule HWeb.DevServerTest do
  use ExUnit.Case, async: false

  alias HWeb.DevServer

  setup do
    keys = [
      {:harness, :start_daemon},
      {:harness, :data_dir},
      {:harness_web, :backend},
      {:harness_web, :http_backend},
      {:harness_web, HWeb.Endpoint}
    ]

    saved = Enum.map(keys, fn {app, key} -> {app, key, Application.fetch_env(app, key)} end)

    on_exit(fn ->
      for {app, key, value} <- saved do
        case value do
          {:ok, value} -> Application.put_env(app, key, value, persistent: true)
          :error -> Application.delete_env(app, key, persistent: true)
        end
      end
    end)

    :ok
  end

  test "requires explicit attach, validates flags, and defaults to loopback" do
    assert {:error, _} = DevServer.parse([])
    assert {:error, _} = DevServer.parse(["--no-attach"])
    assert {:error, _} = DevServer.parse(["--attach", "--unknown"])
    assert {:error, _} = DevServer.parse(["--attach", "extra"])
    assert {:error, _} = DevServer.parse(["--attach", "--port", "0"])
    assert {:error, _} = DevServer.parse(["--attach", "--port", "65536"])
    assert {:error, _} = DevServer.parse(["--attach", "--bind", "0.0.0.0"])
    assert {:error, _} = DevServer.parse(["--attach", "--bind", "not-an-ip"])
    assert {:ok, config} = DevServer.parse(["--attach", "--data-dir", "/tmp/h-dev-unused"])
    assert DevServer.loopback?(config)
    assert DevServer.url(config) == "http://127.0.0.1:4001"

    assert {:ok, config} = DevServer.parse(["--attach", "--bind", "::1"])
    assert DevServer.url(config) == "http://[::1]:4001"
    assert DevServer.loopback?(config)
  end

  test "attach configuration overrides embedded runtime startup before H.Application starts" do
    Application.put_env(:harness, :data_dir, "/unused")
    Application.put_env(:harness, :start_daemon, true)
    assert [_] = H.Application.children()

    {:ok, config} =
      DevServer.parse(["--attach", "--data-dir", "/unused", "--bind", "192.168.1.5"])

    assert :ok = DevServer.configure(config)
    assert [] == H.Application.children()
    assert HWeb.Backend.impl() == HWeb.Backend.HTTP
    assert HWeb.Standalone.listeners() == []
    refute DevServer.loopback?(config)
    endpoint = Application.fetch_env!(:harness_web, HWeb.Endpoint)
    assert endpoint[:check_origin] == ["http://192.168.1.5:4001"]
    assert endpoint[:http] == [ip: {192, 168, 1, 5}, port: 4001]
    refute endpoint[:secret_key_base] =~ "dev_only"
  end

  test "missing credentials and unavailable socket fail without creating data or leaking tokens" do
    dir = Path.join("/private/tmp", "h-dev-probe-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, config} = DevServer.parse(["--attach", "--data-dir", dir])
    assert {:error, message} = DevServer.probe(config)
    assert message =~ "auth.token"
    refute File.exists?(dir)

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "auth.token"), "secret-sentinel")

    unless Process.whereis(Req.FinchSupervisor) do
      start_supervised!({DynamicSupervisor, strategy: :one_for_one, name: Req.FinchSupervisor})
    end

    assert {:error, message} = DevServer.probe(config)
    assert message =~ "Cannot reach"
    refute message =~ "secret-sentinel"
    assert File.ls!(dir) == ["auth.token"]
  end

  test "configuration pins the selected Unix socket despite ambient daemon URL" do
    previous = System.get_env("H_DAEMON_URL")
    System.put_env("H_DAEMON_URL", "http://wrong-daemon.invalid")

    on_exit(fn ->
      if previous,
        do: System.put_env("H_DAEMON_URL", previous),
        else: System.delete_env("H_DAEMON_URL")
    end)

    {:ok, config} = DevServer.parse(["--attach", "--data-dir", "/unused"])
    opts = Keyword.put(DevServer.backend_options(config), :token, "fixture-token")
    assert {:ok, transport} = HWeb.Backend.HTTP.config(opts)
    assert transport.unix_socket == "/unused/api.sock"
    assert transport.base_url == "http://localhost"
  end
end
