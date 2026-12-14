defmodule SsmWeb.Router do
  use SsmWeb, :router

  import SsmWeb.UserAuth

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/api", SsmWeb do
    pipe_through :api

    get "/health", HealthController, :show
  end

  # Key check export for STYLiTE Orbit Monitor's special agent: `ssm_`
  # service token with scope read (the contract's token store and limits).
  pipeline :service_token do
    plug :accepts, ["json"]
    plug SsmWeb.Plugs.ServiceTokenAuth, scope: "read"
  end

  scope "/api/export", SsmWeb do
    pipe_through :service_token

    get "/checkmk", CheckmkExportController, :show
  end

  # mctl contract v1 (mctl-docs contract-v1.md): the shared library plug
  # brings its own bearer auth (`ssm_` service tokens with scopes, SHA-256
  # only), envelope `{data, meta}` / `{error}` and OpenAPI. `/api/v2` and its
  # envelope are untouched.
  forward "/api/mctl/v1", MctlContract.Plug,
    provider: SsmWeb.MctlProvider,
    token_store: MctlContract.Tokens.Ecto,
    auth_hooks: SsmWeb.MctlAuthHooks,
    product: "ssm"

  pipeline :api_v2_auth do
    plug SsmWeb.Api.AuthPlug
  end

  # The python stack's JSON API, kept wire-compatible (plan §7 default):
  # bearer JWT, ApiResponse envelope, stable error codes. login/refresh/logout
  # are public (logout is a stateless client-side no-op), everything else
  # requires an access token.
  scope "/api/v2", SsmWeb.Api do
    pipe_through :api

    post "/auth/login", AuthController, :login
    post "/auth/refresh", AuthController, :refresh
    post "/auth/logout", AuthController, :logout

    scope "/" do
      pipe_through :api_v2_auth

      get "/auth/me", AuthController, :me

      get "/hosts", HostController, :index
      post "/hosts", HostController, :create
      get "/hosts/:id", HostController, :show
      patch "/hosts/:id", HostController, :update
      delete "/hosts/:id", HostController, :delete
      get "/hosts/:id/managed-logins", ManagedLoginController, :index
      delete "/hosts/:id/managed-logins/:login", ManagedLoginController, :delete

      get "/users", UserController, :index
      post "/users", UserController, :create
      get "/users/:id", UserController, :show
      patch "/users/:id", UserController, :update
      delete "/users/:id", UserController, :delete

      get "/keys", KeyController, :index
      post "/keys", KeyController, :create
      get "/keys/:id", KeyController, :show
      patch "/keys/:id", KeyController, :update
      delete "/keys/:id", KeyController, :delete

      get "/authorizations", AuthorizationController, :index
      post "/authorizations", AuthorizationController, :create
      get "/authorizations/:id", AuthorizationController, :show
      patch "/authorizations/:id", AuthorizationController, :update
      delete "/authorizations/:id", AuthorizationController, :delete

      get "/activity-log", ActivityLogController, :index
      get "/info", InfoController, :show

      get "/diffs/:host_id", DiffController, :show
      post "/diffs/:host_id/sync", DiffController, :sync
    end
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug SsmWeb.TimeZonePlug
    plug :fetch_live_flash
    plug :put_root_layout, html: {SsmWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_user
    plug :fetch_design
  end

  pipeline :oidc_backchannel do
    plug :accepts, ["html", "json"]
  end

  # Theme cookies → assigns for the root layout's data-theme (design pattern
  # from ../dashboard & ../link-shortener; see SsmWeb.Design).
  defp fetch_design(conn, _opts) do
    conn = fetch_cookies(conn)
    design = SsmWeb.Design.validate(conn.cookies["ssm_design"])
    mode = SsmWeb.Design.validate_mode(conn.cookies["ssm_mode"])

    conn
    |> assign(:design, design)
    |> assign(:mode, mode)
    |> assign(:theme, SsmWeb.Design.theme(design, mode))
  end

  scope "/", SsmWeb do
    pipe_through :browser

    get "/", PageController, :home
    post "/session", SessionController, :create

    # Generic OIDC login (oidc-client-v1); 404 while OIDC_ISSUER is unset.
    get "/auth/oidc/login", OIDCController, :login
    get "/auth/oidc/callback", OIDCController, :callback
    delete "/sign-out", SessionController, :delete

    # Theme choice works pre-login too (the login page is themed).
    post "/design", DesignController, :design
    post "/design/mode", DesignController, :mode

    live_session :auth, on_mount: [SsmWeb.TimeZoneHook, {SsmWeb.UserAuth, :live_no_user}] do
      live "/sign-in", LoginLive
    end
  end

  # Back-channel logout: server-to-server, no session, no CSRF (the signed
  # logout_token is the credential).
  scope "/", SsmWeb do
    pipe_through :oidc_backchannel

    post "/auth/oidc/backchannel-logout", OIDCController, :backchannel_logout
  end

  scope "/", SsmWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/access/export", AuthorizationExportController, :export
  end

  # The pages were called "Authorizations" before ADR-0014 phase 1: old
  # bookmarks and links keep working (permanent, query string kept).
  scope "/", SsmWeb do
    get "/authorizations", LegacyRedirectController, :access
    get "/authorizations/export", LegacyRedirectController, :access_export
  end

  scope "/", SsmWeb do
    pipe_through :browser

    live_session :authenticated,
      on_mount: [SsmWeb.TimeZoneHook, {SsmWeb.UserAuth, :live_user_required}] do
      live "/dashboard", DashboardLive
      live "/hosts", DiffLive, :hosts
      live "/users", UsersLive
      live "/users/:id", UserLive
      live "/keys", KeysLive
      live "/access", AuthorizationsLive
      live "/grants", GrantsLive
      live "/diff", DiffLive, :diff
      live "/activities", ActivitiesLive
      live "/settings/api-tokens", ApiTokensLive
      live "/cert-authorities", CertAuthoritiesLive
    end
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:ssm, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: SsmWeb.Telemetry
    end
  end
end
