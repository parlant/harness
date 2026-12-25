defmodule HWeb.DevAuthorityTest do
  use ExUnit.Case, async: false

  setup do
    previous = Application.fetch_env!(:harness_web, HWeb.Endpoint)

    Application.put_env(
      :harness_web,
      HWeb.Endpoint,
      Keyword.merge(previous, server: false, dev_attach_authority: {"::1", 4001})
    )

    on_exit(fn -> Application.put_env(:harness_web, HWeb.Endpoint, previous) end)
    start_supervised!({Phoenix.PubSub, name: HWeb.PubSub})
    start_supervised!(HWeb.Endpoint)

    listener =
      start_supervised!(
        {Bandit, plug: HWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(listener)
    {:ok, port: port}
  end

  test "Bandit's bracketed IPv6 authority is accepted, unrelated hosts and ports rejected", ctx do
    assert request(ctx.port, "[::1]:4001") =~ "HTTP/1.1 200"
    assert request(ctx.port, "[::1]:4002") =~ "HTTP/1.1 421"
    assert request(ctx.port, "evil.invalid:4001") =~ "HTTP/1.1 421"
  end

  defp request(port, host) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      :ok =
        :gen_tcp.send(socket, "GET /login HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")

      {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
      response
    after
      :gen_tcp.close(socket)
    end
  end
end
