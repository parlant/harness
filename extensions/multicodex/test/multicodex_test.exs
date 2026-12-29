defmodule Extensions.MultiCodexTest do
  use ExUnit.Case, async: false

  alias Extensions.MultiCodex
  alias Extensions.MultiCodex.Usage

  test "only accepts an explicit pool of at least two configured aliases" do
    assert {:error, :invalid_multicodex_settings} =
             MultiCodex.configure(%{"sources" => ["one"]}, %{})

    assert {:error, :invalid_multicodex_settings} =
             MultiCodex.configure(
               %{"sources" => ["one", "two"], "wait_when_exhausted" => "yes"},
               %{}
             )

    assert {:ok,
            %{
              codex_account_policy: %{sources: ["one", "two"], module: MultiCodex},
              status_projections: [%{namespace: "account_pool", module: MultiCodex}],
              children: [{MultiCodex, child_opts}]
            }} =
             MultiCodex.configure(
               %{"sources" => ["one", "two"], "wait_when_exhausted" => false},
               %{pubsub: :custom_pubsub}
             )

    assert child_opts[:wait_when_exhausted] == false
    assert child_opts[:pubsub] == :custom_pubsub
  end

  test "usage is based on explicit windows, explicit credits, and workspace spend limits" do
    now = 1000

    body = %{
      "rate_limit" => %{
        "allowed" => true,
        "limit_reached" => false,
        "primary_window" => %{"used_percent" => 30, "reset_at" => now + 10},
        "secondary_window" => %{"used_percent" => 20, "reset_at" => now + 100}
      }
    }

    assert Usage.parse(body, now) == {:ok, {:quota, 30}, 10_000}
    assert Usage.parse_detailed(body, now) == {:ok, {:quota, 30}, 10_000, %{reset_ms: nil}}

    exhausted = put_in(body["rate_limit"]["limit_reached"], true)
    assert Usage.parse(exhausted, now) == {:ok, :exhausted, 10_000}
    assert Usage.parse_detailed(exhausted, now) == {:ok, :exhausted, 10_000, %{reset_ms: 10_000}}

    weekly_exhausted =
      body
      |> put_in(["rate_limit", "primary_window", "used_percent"], 45)
      |> put_in(["rate_limit", "secondary_window"], %{
        "used_percent" => 100,
        "reset_at" => now + 500
      })

    assert Usage.parse_detailed(weekly_exhausted, now) ==
             {:ok, :exhausted, 10_000, %{reset_ms: 500_000}}

    weekly_credits = Map.put(weekly_exhausted, "credits", %{"has_credits" => true})

    assert Usage.parse(weekly_credits, now) == {:ok, :credits, 10_000}

    assert Usage.parse_detailed(weekly_credits, now) ==
             {:ok, :credits, 10_000, %{reset_ms: 500_000}}

    credits = Map.put(exhausted, "credits", %{"has_credits" => true})
    assert Usage.parse(credits, now) == {:ok, :credits, 10_000}

    assert Usage.parse(
             Map.put(credits, "rate_limit_reached_type", %{"type" => "future_limit"}),
             now
           ) == :unavailable

    spend_blocked =
      Map.put(credits, "spend_control", %{
        "reached" => true,
        "individual_limit" => %{"reset_after_seconds" => 900}
      })

    assert Usage.parse(spend_blocked, now) == {:ok, :blocked, 10_000}

    assert Usage.parse_detailed(spend_blocked, now) ==
             {:ok, :blocked, 10_000, %{reset_ms: 900_000}}

    assert Usage.parse(Map.put(credits, "spend_control", %{"reached" => true}), now) ==
             {:ok, :blocked, 10_000}

    assert Usage.parse(%{"rate_limit" => %{}, "credits" => %{"has_credits" => true}}, now) ==
             :unavailable
  end

  test "observes credentials independently, ranks quota before opted-in credits, and excludes a rejected alias" do
    dir = Path.join(System.tmp_dir!(), "multicodex-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    sources = ~w(full light credits)
    {:ok, vault, _} = H.Accounts.Vault.open(dir, [])

    for source <- sources do
      :ok =
        H.Accounts.Vault.write(vault, source, %{
          "account_id" => source,
          "subject" => source,
          "access_token" => "token-#{source}",
          "refresh_token" => "refresh-#{source}",
          "expires_at_ms" => System.system_time(:millisecond) + 120_000
        })
    end

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    test = self()

    fetch = fn %{account_id: source} ->
      send(test, {:probe, source})
      capacity = %{"full" => {:quota, 60}, "light" => {:quota, 10}, "credits" => :credits}[source]
      {:ok, capacity, 10_000}
    end

    opts = [sources: sources, accounts: accounts, poll_ms: 30_000, fetch: fetch]
    start_supervised!({MultiCodex, opts ++ [allow_credits: false]})
    assert_receive {:probe, "credits"}, 1000
    assert_order(sources, ["light", "full"])
    :ok = stop_supervised!(MultiCodex)
    start_supervised!({MultiCodex, opts ++ [allow_credits: true]})
    assert_receive {:probe, "credits"}, 1000
    assert_order(sources, ["light", "full", "credits"])
    assert MultiCodex.rejected("model", "light", :invalid_token) == :ok
    assert MultiCodex.order("model", sources) == ["full", "credits"]
    assert MultiCodex.order("model", ["not-configured"]) == []
    assert MultiCodex.rejected("model", "full", :rate_limited) == :ok
    assert MultiCodex.order("model", sources) == []
  end

  test "projects cached account_pool status with remaining TTL and zero provider I/O" do
    dir = Path.join(System.tmp_dir!(), "multicodex-proj-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    sources = ~w(alpha beta)
    {:ok, vault, _} = H.Accounts.Vault.open(dir, [])

    for source <- sources do
      :ok =
        H.Accounts.Vault.write(vault, source, %{
          "account_id" => source,
          "subject" => source,
          "access_token" => "token-#{source}",
          "refresh_token" => "refresh-#{source}",
          "expires_at_ms" => System.system_time(:millisecond) + 120_000
        })
    end

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    # Not running yet -> :omit
    scope = %{session_id: "s1", conversation_id: "1", model: "openai_codex:gpt-6.2-sol"}
    assert MultiCodex.project(scope) == :omit

    probes = :atomics.new(1, [])
    test = self()

    fetch = fn %{account_id: source} ->
      count = :atomics.add_get(probes, 1, 1)
      send(test, {:proj_probe, source, count})

      case source do
        "alpha" -> {:ok, {:quota, 25}, 5_000}
        "beta" -> {:ok, :exhausted, 8_000}
      end
    end

    start_supervised!(
      {MultiCodex,
       sources: sources, accounts: accounts, poll_ms: 30_000, allow_credits: false, fetch: fetch}
    )

    assert_receive {:proj_probe, "alpha", 1}, 1_000
    assert_receive {:proj_probe, "beta", 2}, 1_000
    assert_order(sources, ["alpha"])

    probes_before = :atomics.get(probes, 1)

    assert {:ok, %{"state" => "available", "eligible_sources" => 1}, ttl1} =
             MultiCodex.project(scope)

    assert ttl1 > 0 and ttl1 <= 5_000

    Process.sleep(40)

    assert {:ok, %{"state" => "available", "eligible_sources" => 1}, ttl2} =
             MultiCodex.project(scope)

    assert ttl2 < ttl1
    # Zero provider I/O on projection reads
    assert :atomics.get(probes, 1) == probes_before

    # When alpha is rejected, eligible_sources drops to 0 ("unavailable")
    assert MultiCodex.rejected("openai_codex:gpt-6.2-sol", "alpha", :invalid_token) == :ok

    assert {:ok, %{"state" => "unavailable", "eligible_sources" => 0}, ttl3} =
             MultiCodex.project(scope)

    assert ttl3 > 0 and ttl3 <= 8_000

    # Rate limit clears cache -> :omit until next poll
    assert MultiCodex.rejected("openai_codex:gpt-6.2-sol", "beta", :rate_limited) == :ok
    assert MultiCodex.project(scope) == :omit
    assert :atomics.get(probes, 1) == probes_before
  end

  test "reports unavailable diagnostics, status notes, wait_when_exhausted: false, and broadcasts generic wait_signal on recovery" do
    dir = Path.join(System.tmp_dir!(), "multicodex-diag-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    sources = ~w(first second)
    {:ok, vault, _} = H.Accounts.Vault.open(dir, [])

    for source <- sources do
      :ok =
        H.Accounts.Vault.write(vault, source, %{
          "account_id" => source,
          "subject" => source,
          "access_token" => "token-#{source}",
          "refresh_token" => "refresh-#{source}",
          "expires_at_ms" => System.system_time(:millisecond) + 120_000
        })
    end

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    pubsub = :"multicodex_pubsub_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    {:ok, _} = Registry.register(pubsub, {:wait_signal, "account_policy:openai_codex"}, nil)

    phase = :atomics.new(1, [])
    :atomics.put(phase, 1, 1)
    test = self()

    fetch = fn %{account_id: source} ->
      send(test, {:probe, source, :atomics.get(phase, 1)})

      case {:atomics.get(phase, 1), source} do
        {1, "first"} -> {:ok, :credits, 30_000, %{reset_ms: 120_000}}
        {1, "second"} -> {:ok, :credits, 30_000, %{reset_ms: 60_000}}
        {2, _} -> {:ok, {:quota, 15}, 30_000, %{reset_ms: nil}}
      end
    end

    start_supervised!(
      {MultiCodex,
       sources: sources,
       accounts: accounts,
       poll_ms: 30_000,
       allow_credits: false,
       wait_when_exhausted: true,
       pubsub: pubsub,
       fetch: fetch}
    )

    assert_receive {:probe, "second", 1}, 1_000
    assert_order(sources, [])

    diag = MultiCodex.unavailable("openai_codex:gpt-6.2-sol", sources)
    assert diag.code == "codex_pool_credits_disabled"
    assert diag.message =~ "allow_credits is false"
    assert diag.summary == "Codex pool included quota exhausted (allow_credits: false)"
    assert diag.wait == true
    assert diag.wait_title == "Waiting for eligible Codex account"
    assert is_binary(diag.wait_detail)
    assert is_integer(diag.resumes_at_ms)
    now_sys = System.system_time(:millisecond)
    assert diag.resumes_at_ms > now_sys + 40_000 and diag.resumes_at_ms < now_sys + 80_000

    status = MultiCodex.status(sources)
    assert status.status_note =~ "MultiCodex pool"
    assert status.status_note =~ "credits disabled"
    assert status.status_note =~ "auto-wait on"
    assert status.sources["first"] =~ "pool: credits disabled"
    assert status.sources["second"] =~ "pool: credits disabled"

    refute_receive {:wait_signal, "account_policy:openai_codex"}, 50

    # Flip probe to eligible quota and trigger a fresh poll tick.
    :atomics.put(phase, 1, 2)
    send(Process.whereis(MultiCodex), :tick)

    assert_receive {:probe, "first", 2}, 1_000
    assert_receive {:wait_signal, "account_policy:openai_codex"}, 1_000
    assert_order(sources, ["first", "second"])

    recovered_status = MultiCodex.status(sources)

    assert recovered_status.sources == %{
             "first" => "pool: eligible",
             "second" => "pool: eligible"
           }

    # Verify auth_cooldown diagnostic + wait_when_exhausted: false
    :ok = stop_supervised!(MultiCodex)

    start_supervised!(
      {MultiCodex,
       sources: sources,
       accounts: accounts,
       poll_ms: 30_000,
       allow_credits: false,
       wait_when_exhausted: false,
       pubsub: pubsub,
       fetch: fn %{account_id: source} ->
         send(test, {:probe_no_wait, source})
         {:ok, :exhausted, 30_000, %{reset_ms: 30_000}}
       end}
    )

    assert_receive {:probe_no_wait, "second"}, 1_000
    assert_order(sources, [])

    no_wait_diag = MultiCodex.unavailable("openai_codex:gpt-6.2-sol", sources)
    assert no_wait_diag.code == "codex_pool_quota_exhausted"
    assert no_wait_diag.wait == false
    assert is_integer(no_wait_diag.resumes_at_ms)

    assert MultiCodex.rejected("openai_codex:gpt-6.2-sol", "first", :invalid_token) == :ok
    assert MultiCodex.rejected("openai_codex:gpt-6.2-sol", "second", :invalid_token) == :ok

    cooldown_diag = MultiCodex.unavailable("openai_codex:gpt-6.2-sol", sources)
    assert cooldown_diag.code == "codex_pool_auth_cooldown"
    assert cooldown_diag.wait == false
    assert cooldown_diag.resumes_at_ms > System.system_time(:millisecond)
  end

  test "returns nil unavailable when all pooled aliases lack credentials" do
    dir = Path.join(System.tmp_dir!(), "multicodex-unauth-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    sources = ~w(a b)

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    start_supervised!(
      {MultiCodex,
       sources: sources,
       accounts: accounts,
       poll_ms: 30_000,
       allow_credits: false,
       fetch: fn _ -> flunk("should not fetch without credentials") end}
    )

    wait_until(fn ->
      MultiCodex.unavailable("openai_codex:gpt-6.2-sol", sources) == nil
    end)

    assert %{
             status_note: note,
             sources: %{
               "a" => "pool: unavailable",
               "b" => "pool: unavailable"
             }
           } = MultiCodex.status(sources)

    assert note =~ "MultiCodex pool"
  end

  defp wait_until(fun, tries \\ 100) do
    if fun.() or tries == 0 do
      assert fun.()
    else
      await_multicodex_step()
      wait_until(fun, tries - 1)
    end
  end

  defp assert_order(candidates, expected, tries \\ 50) do
    order = MultiCodex.order("model", candidates)

    if order == expected or tries == 0 do
      assert order == expected
    else
      await_multicodex_step()
      assert_order(candidates, expected, tries - 1)
    end
  end

  defp await_multicodex_step do
    case :sys.get_state(MultiCodex) do
      %{job: %{pid: pid}} when is_pid(pid) ->
        mon = Process.monitor(pid)
        assert_receive {:DOWN, ^mon, :process, ^pid, _}, 1_000
        _ = :sys.get_state(MultiCodex)

      _ ->
        receive do
        after
          5 -> :ok
        end
    end
  end

  test "set_allow_credits/1 updates eligibility live and wakes waiting runs" do
    dir =
      Path.join(System.tmp_dir!(), "h-multicodex-credits-#{System.unique_integer([:positive])}")

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    test = self()
    sources = ~w(first second)
    {:ok, vault, _} = H.Accounts.Vault.open(dir, sources)

    for source <- sources do
      :ok =
        H.Accounts.Vault.write(vault, source, %{
          "account_id" => source,
          "subject" => "sub-#{source}",
          "access_token" => "access-#{source}",
          "refresh_token" => "refresh-#{source}",
          "expires_at_ms" => System.system_time(:millisecond) + 120_000
        })
    end

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    pubsub = :"MultiCodexCreditsPubSub_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: pubsub})
    {:ok, _} = Registry.register(pubsub, {:wait_signal, "account_policy:openai_codex"}, :ok)

    fetch = fn %{account_id: source} ->
      send(test, {:probe_credits_toggle, source})
      {:ok, :credits, 30_000, %{reset_ms: 60_000}}
    end

    start_supervised!(
      {MultiCodex,
       sources: sources,
       accounts: accounts,
       poll_ms: 30_000,
       allow_credits: false,
       wait_when_exhausted: true,
       pubsub: pubsub,
       fetch: fetch}
    )

    assert_receive {:probe_credits_toggle, "second"}, 1_000
    assert MultiCodex.order("openai_codex:gpt-5", sources) == []
    assert MultiCodex.status(sources).allow_credits == false

    assert :ok = MultiCodex.set_allow_credits(true)
    assert_receive {:wait_signal, "account_policy:openai_codex"}, 1_000
    assert MultiCodex.status(sources).allow_credits == true
    assert MultiCodex.order("openai_codex:gpt-5", sources) == ["first", "second"]

    assert :ok = MultiCodex.set_allow_credits(false)
    assert MultiCodex.status(sources).allow_credits == false
    assert MultiCodex.order("openai_codex:gpt-5", sources) == []
  end

  test "recovers from unlinked probe worker crash, resets discard_probe? after in-flight rate_limited probe, and rejects invalid valid_ms" do
    dir =
      Path.join(System.tmp_dir!(), "h-multicodex-edge-#{System.unique_integer([:positive])}")

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)

    sources = ~w(first second)
    {:ok, vault, _} = H.Accounts.Vault.open(dir, sources)

    for source <- sources do
      :ok =
        H.Accounts.Vault.write(vault, source, %{
          "account_id" => source,
          "subject" => "sub-#{source}",
          "access_token" => "access-#{source}",
          "refresh_token" => "refresh-#{source}",
          "expires_at_ms" => System.system_time(:millisecond) + 120_000
        })
    end

    accounts =
      start_supervised!(
        {H.Accounts,
         sources: sources, data_dir: dir, http: fn _ -> flunk("unexpected authentication") end}
      )

    gate = make_ref()
    parent = self()
    cycle = :atomics.new(1, [])
    :atomics.put(cycle, 1, 1)

    fetch = fn %{account_id: source} ->
      case {:atomics.get(cycle, 1), source} do
        {1, "first"} ->
          # Crash unlinked worker without delivering {:observed, ...}
          Process.exit(self(), :kill)

        {1, "second"} ->
          send(parent, {:second_probed, 1})
          # Invalid non-positive valid_ms (0) must be ignored rather than cached
          {:ok, {:quota, 90}, 0}

        {2, "first"} ->
          send(parent, {:first_gated, self()})

          receive do
            {:release, ^gate} -> {:ok, {:quota, 80}, 30_000}
          end

        {2, "second"} ->
          send(parent, {:second_probed, 2})
          {:ok, {:quota, 70}, 30_000}
      end
    end

    start_supervised!(
      {MultiCodex,
       sources: sources, accounts: accounts, poll_ms: 50, allow_credits: false, fetch: fetch}
    )

    assert_receive {:second_probed, 1}, 1_000
    assert MultiCodex.order("openai_codex:gpt-5", sources) == []

    # Advance to cycle 2: while "first" probe is in-flight, send :rate_limited rejection.
    # "first"'s pre-rejection probe is discarded, while "second" (probed AFTER rejection) IS kept!
    :atomics.put(cycle, 1, 2)
    assert_receive {:first_gated, first_worker}, 1_000
    assert :ok = MultiCodex.rejected("openai_codex:gpt-5", "first", :rate_limited)
    send(first_worker, {:release, gate})

    assert_receive {:second_probed, 2}, 1_000
    assert_order(sources, ["second"])
  end
end
