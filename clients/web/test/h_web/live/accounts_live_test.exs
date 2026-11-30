defmodule HWeb.AccountsLiveTest do
  use HWeb.ConnCase, async: false

  defmodule CatalogueBackend do
    def list_models(opts), do: HWeb.Backend.InVM.list_models(opts)
    def list_all_stock_models(_opts), do: Application.fetch_env!(:harness_web, :test_stock_models)
    def api_keys(opts), do: HWeb.Backend.InVM.api_keys(opts)
    def discover_logins(opts), do: HWeb.Backend.InVM.discover_logins(opts)
  end

  defmodule HTTPCatalogueBackend do
    def list_models(opts), do: HWeb.Backend.HTTP.list_models(opts)
    def list_all_stock_models(opts), do: HWeb.Backend.HTTP.list_all_stock_models(opts)
    def api_keys(opts), do: HWeb.Backend.InVM.api_keys(opts)
    def discover_logins(opts), do: HWeb.Backend.InVM.discover_logins(opts)
  end

  defmodule AccountsUnavailableBackend do
    def list_models(opts), do: HWeb.Backend.InVM.list_models(opts)
    def list_all_stock_models(_opts), do: {:error, :offline}
    def api_keys(_opts), do: {:error, :offline}
    def discover_logins(_opts), do: {:error, :offline}
  end

  defmodule PriceResponse do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      models =
        if conn.request_path == "/api/v1/stock-models" do
          [
            %{
              id: "example:model",
              provider: "example",
              name: "Example",
              supports_tools: true,
              supports_reasoning: false,
              price_per_million_tokens: %{input: 0.5, output: 2}
            }
          ]
        else
          []
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, JSON.encode!(%{models: models}))
    end
  end

  test "catalogue combines stock and named models, displays prices and defaults without leaking keys",
       ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})
    key = "fixture-openrouter-private-key"

    assert {:ok, _} =
             H.Accounts.put_api_key(accounts, %{
               "provider" => "openrouter",
               "source" => "default",
               "api_key" => key
             })

    stock = [
      %{
        id: "openrouter:openrouter/auto",
        provider: "openrouter",
        name: "OpenRouter Auto",
        price_per_million_tokens: %{input: -1, output: -1}
      },
      %{
        id: "openrouter:vendor/model",
        provider: "openrouter",
        name: "Router model",
        price_per_million_tokens: %{input: 1.25, output: 3}
      },
      %{
        id: "openai:unknown",
        provider: "openai",
        name: "Unknown",
        price_per_million_tokens: %{input: -1, output: nil}
      },
      %{
        id: "anthropic:free",
        provider: "anthropic",
        name: "Zero",
        price_per_million_tokens: %{"input" => 0, "output" => 0}
      },
      %{
        id: "google:partial",
        provider: "google",
        name: "Partial",
        price_per_million_tokens: %{"input" => 0.001}
      }
    ]

    named = %{
      id: "named:vendor/m",
      provider: "named",
      provider_name: "Named Provider",
      name: "Named model",
      price_per_million_tokens: %{"input" => 0.2, "output" => 0.8}
    }

    current_duplicate = %{
      id: "openrouter:vendor/model",
      provider: "openrouter",
      name: "Router model",
      price_per_million_tokens: nil
    }

    opts =
      ctx.daemon_opts
      |> Keyword.put(:accounts, accounts)
      |> Keyword.update!(:provider_config, &Map.put(&1, :models, [named, current_duplicate]))

    Application.put_env(:harness_web, :daemon_opts, opts)
    Application.put_env(:harness_web, :test_stock_models, {:ok, stock})
    on_exit(fn -> Application.delete_env(:harness_web, :test_stock_models) end)
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    Application.put_env(:harness_web, :backend, CatalogueBackend)

    {:ok, view, html} = live(conn, "/settings/accounts")
    assert has_element?(view, "#catalog-openrouter", "Stored key alias: default")

    assert has_element?(
             view,
             ~s(#catalog-openrouter img[src="/assets/images/catalog/openrouter.svg"])
           )

    assert has_element?(
             view,
             ~s([id="model-openrouter:openrouter/auto"] img[src="/assets/images/catalog/openrouter.svg"])
           )

    assert has_element?(
             view,
             ~s([id="model-openai:unknown"] img[src="/assets/images/catalog/openai.svg"])
           )

    assert has_element?(view, "#catalog-named .provider-mark", "NP")
    icon = get(conn, "/assets/images/catalog/openrouter.svg")
    assert icon.status == 200
    assert icon.resp_body =~ "<svg"
    {:ok, selected_view, _} = live(conn, "/settings/accounts?provider=openrouter")
    assert has_element?(selected_view, ~s(#save-api-key option[value="openrouter"][selected]))
    assert has_element?(view, "#catalog-named", "Named Provider")

    assert has_element?(
             view,
             ~s([id="model-openrouter:vendor/model"]),
             "Input $1.25 · output $3 per million tokens"
           )

    assert has_element?(view, ~s([id="model-openai:unknown"]), "Input unknown · output unknown")
    assert has_element?(view, ~s([id="model-anthropic:free"]), "Input $0 · output $0")
    assert has_element?(view, ~s([id="model-google:partial"]), "Input $0.001 · output unknown")
    assert has_element?(view, ~s([id="model-named:vendor/m"]), "Input $0.2 · output $0.8")
    assert has_element?(view, ~s([id="model-openrouter:openrouter/auto"]), "Variable")
    assert has_element?(view, ~s(#save-api-key input[name="source"][value="default"]))
    assert has_element?(view, ~s(#add-account input[name="source"][value="default"]))
    refute html =~ key
  end

  @tag :stock_catalog_integration
  test "InVM full stock catalogue remains visible independently of configured provider", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})

    opts =
      ctx.daemon_opts
      |> Keyword.put(:accounts, accounts)
      |> Keyword.put(:provider, H.Provider.ReqLLM)
      |> Keyword.put(:provider_config, %{provider: :anthropic, credentials_opts: [env: %{}]})

    Application.put_env(:harness_web, :daemon_opts, opts)
    assert {:ok, stock} = HWeb.Backend.InVM.list_all_stock_models([])
    router_model = Enum.find(stock, &(&1.provider == "openrouter"))
    assert router_model

    {:ok, view, _} = live(log_in_owner(ctx.conn, ctx.owner_token), "/settings/accounts")
    assert has_element?(view, "#catalog-anthropic")
    assert has_element?(view, "#catalog-openai")
    assert has_element?(view, "#catalog-openrouter")
    assert has_element?(view, ~s([id="model-#{router_model.id}"]), "Not in the current picker")

    assert has_element?(view, ~s([id="model-openrouter:openrouter/auto"]), "Variable")

    assert has_element?(
             view,
             ~s([id="model-openrouter:openrouter/auto"]),
             "Not in the current picker"
           )
  end

  @tag :stock_catalog_integration
  test "HTTP stock catalogue shows the daemon's published catalog prices", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})

    opts =
      ctx.daemon_opts
      |> Keyword.put(:accounts, accounts)
      |> Keyword.put(:provider, H.Provider.ReqLLM)
      |> Keyword.put(:provider_config, %{provider: :anthropic, credentials_opts: [env: %{}]})

    Application.put_env(:harness_web, :daemon_opts, opts)
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    previous = Application.get_env(:harness_web, :http_backend)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:harness_web, :http_backend, previous),
        else: Application.delete_env(:harness_web, :http_backend)
    end)

    router_opts = [
      auth_table: opts[:auth_table],
      auth_server: opts[:auth_server],
      daemon: H.Daemon,
      daemon_opts: opts
    ]

    Application.put_env(:harness_web, :http_backend,
      daemon_url: "http://127.0.0.1:4000",
      token: ctx.owner_token,
      req_opts: [plug: {H.HTTP.Router, router_opts}]
    )

    Application.put_env(:harness_web, :backend, HTTPCatalogueBackend)
    {:ok, view, _} = live(conn, "/settings/accounts")
    assert has_element?(view, "#catalog-openrouter")

    assert has_element?(
             view,
             ~s([id="model-anthropic:claude-sonnet-4-6"]),
             "Input $3.0 · output $15.0"
           )

    refute has_element?(view, "#catalogue-note")
  end

  test "HTTP catalogue renders price metadata from JSON without inventing other entries", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    previous = Application.get_env(:harness_web, :http_backend)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:harness_web, :http_backend, previous),
        else: Application.delete_env(:harness_web, :http_backend)
    end)

    Application.put_env(:harness_web, :http_backend,
      daemon_url: "http://127.0.0.1:4000",
      token: ctx.owner_token,
      req_opts: [plug: {PriceResponse, []}]
    )

    Application.put_env(:harness_web, :backend, HTTPCatalogueBackend)
    {:ok, view, _} = live(conn, "/settings/accounts")

    assert has_element?(view, ~s([id="model-example:model"]), "Input $0.5 · output $2")
    refute has_element?(view, ~s([id="model-openrouter:openrouter/auto"]))
    refute has_element?(view, "#catalogue-note")
  end

  test "account failures are visible without offering unavailable actions", ctx do
    conn = log_in_owner(ctx.conn, ctx.owner_token)
    Application.put_env(:harness_web, :backend, AccountsUnavailableBackend)

    {:ok, view, _} = live(conn, "/settings/accounts")
    assert has_element?(view, "[role=alert]", "API-key profiles are unavailable")
    assert has_element?(view, "[role=alert]", "Codex account status is unavailable")
    assert has_element?(view, "#catalogue-note", "unavailable")
    refute has_element?(view, "#save-api-key")
    refute has_element?(view, "#add-account")
    refute has_element?(view, "#codex-accounts button", "Set up device login")
    refute has_element?(view, "#catalog-openai_codex")
  end

  test "full stock catalogue failures and empty results fall back to current models", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    Application.put_env(:harness_web, :backend, CatalogueBackend)
    on_exit(fn -> Application.delete_env(:harness_web, :test_stock_models) end)

    for {result, message} <- [
          {{:error, :offline}, "unavailable"},
          {{:ok, []}, "no stock models"}
        ] do
      Application.put_env(:harness_web, :test_stock_models, result)
      {:ok, view, _} = live(conn, "/settings/accounts")
      assert has_element?(view, "#catalogue-note", message)
      assert has_element?(view, "#catalog-fake")
    end
  end

  test "owner adds an alias and starts and cancels sign-in without a session", ctx do
    assert {:error, {:redirect, %{to: "/login"}}} = live(ctx.conn, "/settings/accounts")
    owner = self()

    http = fn opts ->
      send(owner, {:auth_post, opts[:url]})

      {:ok,
       %Req.Response{
         status: 200,
         body: %{
           "device_auth_id" => "fixture-private-id",
           "user_code" => "ABCD-1234",
           "interval" => 5
         }
       }}
    end

    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: [], http: http})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _} = live(conn, "/settings/accounts")

    assert view |> form("#add-account", %{source: "work"}) |> render_submit() =~ "stock active"
    assert H.Accounts.Config.read(ctx.data_dir) == {:ok, ["work"], "work"}
    render_click(element(view, "#account-work button", "Sign in"))
    assert_receive {:auth_post, "https://auth.openai.com/api/accounts/deviceauth/usercode"}
    assert render_click(element(view, "#device-flow button", "Cancel login")) =~ "cancelled"
    refute render(view) =~ "fixture-private-id"
    assert H.Daemon.list_sessions(ctx.daemon_opts) == []
  end

  test "owner writes API keys using a normal POST and no secret is echoed", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: []})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = ctx.conn |> log_in_owner(ctx.owner_token) |> get("/settings/accounts")
    [_, csrf] = Regex.run(~r/name="_csrf_token"\s+value="([^"]+)"/, conn.resp_body)
    secret = "fixture-key-not-for-output"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        out =
          post(recycle(conn), "/settings/accounts/keys", %{
            "_csrf_token" => csrf,
            "provider" => "openai",
            "source" => "work",
            "api_key" => secret
          })

        assert redirected_to(out) == "/settings/accounts"
        page = get(recycle(out), "/settings/accounts")
        assert page.resp_body =~ "work"
        refute page.resp_body =~ secret
      end)

    refute log =~ secret
    assert {:ok, %{api_key: ^secret}} = H.Accounts.resolve_api_key(accounts, :openai)
  end

  defmodule FakeStatusPolicy do
    @behaviour H.Provider.AccountPolicy
    @impl true
    def order(_, _), do: []
    @impl true
    def rejected(_, _, _), do: :ok

    @impl true
    def status(_sources) do
      %{
        status_note: "Managed selection active · auto-wait on",
        sources: %{
          "personal" => "temporarily resting",
          "work" => "ready"
        }
      }
    end
  end

  test "displays generic provider and per-source status notes when supplied by discovery",
       ctx do
    accounts =
      start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: ["personal", "work"]})

    policy = %{module: FakeStatusPolicy, sources: ["personal", "work"]}

    Application.put_env(
      :harness_web,
      :daemon_opts,
      ctx.daemon_opts
      |> Keyword.put(:accounts, accounts)
      |> Keyword.put(:codex_account_policy, policy)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, _view, html} = live(conn, "/settings/accounts")

    assert html =~ "id=\"provider-status-note\""
    assert html =~ "Managed selection active · auto-wait on"
    assert html =~ "temporarily resting"
    assert html =~ "ready"
  end

  test "owner can remove API keys via POST and Codex accounts via LiveView", ctx do
    accounts =
      start_supervised!(
        {H.Accounts, data_dir: ctx.data_dir, sources: ["personal", "work"], active: "personal"}
      )

    assert {:ok, _} =
             H.Accounts.put_api_key(accounts, %{
               "provider" => "openai",
               "source" => "primary",
               "api_key" => "sk-fixture-primary"
             })

    assert {:ok, _} =
             H.Accounts.put_api_key(accounts, %{
               "provider" => "openai",
               "source" => "backup",
               "api_key" => "sk-fixture-backup"
             })

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, _view, html} = live(conn, "/settings/accounts")
    assert html =~ ~s(id="key-openai-primary")
    assert html =~ ~s(id="key-openai-backup")
    assert html =~ ~s(id="account-personal")
    assert html =~ ~s(id="account-work")

    # Remove API key via CSRF-protected POST
    page = get(conn, "/settings/accounts")
    [_, csrf] = Regex.run(~r/name="_csrf_token"\s+value="([^"]+)"/, page.resp_body)

    removed_conn =
      post(recycle(page), "/settings/accounts/keys/remove", %{
        "_csrf_token" => csrf,
        "provider" => "openai",
        "source" => "primary"
      })

    assert redirected_to(removed_conn) == "/settings/accounts"
    after_page = get(recycle(removed_conn), "/settings/accounts")
    refute after_page.resp_body =~ ~s(id="key-openai-primary")
    assert after_page.resp_body =~ ~s(id="key-openai-backup")
    assert {:ok, %{api_key: "sk-fixture-backup"}} = H.Accounts.resolve_api_key(accounts, :openai)

    # Remove Codex account via LiveView
    {:ok, view, _} = live(conn, "/settings/accounts")
    render_click(element(view, "#account-personal button", "Remove"))
    refute has_element?(view, "#account-personal")
    assert has_element?(view, "#account-work")
    assert H.Accounts.Config.read(ctx.data_dir) == {:ok, ["work"], "work"}
  end

  test "renders two-pane tabs and toggles Codex workspace credits live", ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: ["work"]})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _html} = live(conn, "/settings/accounts")

    assert has_element?(view, ~s(#accounts-tab-catalogue[aria-selected="true"]))
    assert has_element?(view, "#accounts-tab-keys")
    assert has_element?(view, "#accounts-tab-codex")

    view |> element("#accounts-tab-codex") |> render_click()
    assert has_element?(view, ~s(#accounts-tab-codex[aria-selected="true"]))
    assert has_element?(view, ~s(#accounts-codex-credits-btn[aria-checked="false"]), "Disabled")

    view |> element("#accounts-codex-credits-btn") |> render_click()
    assert has_element?(view, ~s(#accounts-codex-credits-btn[aria-checked="true"]), "Allowed")
    assert H.Accounts.codex_allow_credits(accounts) == true

    view |> element("#accounts-tab-keys") |> render_click()
    assert has_element?(view, ~s(#accounts-tab-keys[aria-selected="true"]))
    assert has_element?(view, "#save-api-key")

    view |> element("#accounts-tab-providers") |> render_click()
    assert has_element?(view, ~s(#accounts-tab-providers[aria-selected="true"]))
    assert has_element?(view, "#provider-settings")
  end

  test "/settings unified screen opens Settings with Providers integrated and no standalone Providers nav link",
       ctx do
    accounts = start_supervised!({H.Accounts, data_dir: ctx.data_dir, sources: ["work"]})

    Application.put_env(
      :harness_web,
      :daemon_opts,
      Keyword.put(ctx.daemon_opts, :accounts, accounts)
    )

    conn = log_in_owner(ctx.conn, ctx.owner_token)
    {:ok, view, _html} = live(conn, "/settings")

    assert has_element?(view, ".app-bar h1", "Settings")
    assert has_element?(view, ~s(#app-menu a[href="/settings"][aria-current="page"]), "Settings")
    refute has_element?(view, ~s(#app-menu a[href="/settings/providers"]))
    assert has_element?(view, "#accounts-tab-catalogue")
    assert has_element?(view, "#accounts-tab-keys")
    assert has_element?(view, "#accounts-tab-codex")
    assert has_element?(view, "#accounts-tab-providers")

    # Navigating directly to /settings/providers opens the Providers tab inside Settings
    {:ok, providers_view, _html} = live(conn, "/settings/providers")
    assert has_element?(providers_view, ".app-bar h1", "Settings")
    assert has_element?(providers_view, ~s(#accounts-tab-providers[aria-selected="true"]))
    assert has_element?(providers_view, "#accounts-pane-providers:not([hidden])")
  end
end
