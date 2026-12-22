defmodule H.Daemon.NetworkTest do
  use ExUnit.Case, async: true

  alias H.Daemon.Network

  @moduletag :tmp_dir

  describe "check_bind_addresses/1" do
    test "accepts loopback" do
      assert Network.check_bind_addresses([{127, 0, 0, 1}]) == :ok
    end

    test "reports an unavailable address without dropping configured listeners" do
      assert Network.check_bind_addresses([{127, 0, 0, 1}, {192, 0, 2, 1}]) ==
               {:error,
                {:network_config,
                 "Cannot bind 192.0.2.1 (eaddrnotavail). " <>
                   "Bring up its interface or remove the address from network.json"}}
    end
  end

  describe "load/1" do
    test "defaults to loopback if the file is absent", %{tmp_dir: dir} do
      assert Network.load(dir) == {:ok, [{127, 0, 0, 1}]}
    end

    test "loads both configured addresses, prioritizing loopback for discovery", %{tmp_dir: dir} do
      File.write!(
        Path.join(dir, "network.json"),
        ~s({"bind_addresses":["10.10.10.4","127.0.0.1"]})
      )

      assert Network.load(dir) == {:ok, [{127, 0, 0, 1}, {10, 10, 10, 4}]}
    end

    test "refuses malformed, wildcard, duplicate and nonliteral settings", %{tmp_dir: dir} do
      for body <- [
            "not JSON",
            ~s({"bind_adresses":["127.0.0.1"]}),
            ~s({"bind_addresses":[]}),
            ~s({"bind_addresses":["0.0.0.0"]}),
            ~s({"bind_addresses":["localhost"]}),
            ~s({"bind_addresses":["127.0.0.1","127.0.0.1"]})
          ] do
        File.write!(Path.join(dir, "network.json"), body)
        assert {:error, {:network_config, _}} = Network.load(dir)
      end
    end
  end
end
