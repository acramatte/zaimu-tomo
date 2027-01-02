defmodule ZaimuTomoWeb.Router do
  use ZaimuTomoWeb, :router

  import Oban.Web.Router
  import Phoenix.LiveDashboard.Router
  import ZaimuTomoWeb.UserAuth

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ZaimuTomoWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope_for_user
  end

  scope "/", ZaimuTomoWeb do
    get "/health", HealthController, :show
    get "/up", HealthController, :show
  end

  # Operator telemetry and job dashboards, available in every environment
  # behind the existing user session plus the ADMIN_EMAILS allowlist
  # (fail-closed when unset). Kept outside `live_session :require_authenticated_user`
  # because both dashboards define their own LiveView session and root layout.
  scope "/admin" do
    pipe_through [:browser, :require_authenticated_user, :require_admin_user]

    get "/year-in-review", ZaimuTomoWeb.YearInReviewController, :preview
    post "/year-in-review/notify", ZaimuTomoWeb.YearInReviewController, :notify

    live_dashboard "/dashboard",
      metrics: ZaimuTomoWeb.Telemetry,
      metrics_history: {ZaimuTomoWeb.Telemetry.MetricsHistory, :metrics_history, []},
      ecto_repos: [ZaimuTomo.Repo],
      home_app: {"ZaimuTomo", :zaimu_tomo},
      on_mount: [{ZaimuTomoWeb.UserAuth, :require_admin}]

    oban_dashboard("/oban",
      resolver: ZaimuTomoWeb.ObanWebResolver,
      on_mount: [{ZaimuTomoWeb.UserAuth, :require_admin}]
    )
  end

  # Enable Swoosh mailbox preview in development
  if Application.compile_env(:zaimu_tomo, :dev_routes) do
    scope "/dev" do
      pipe_through :browser

      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  ## Authentication routes

  scope "/", ZaimuTomoWeb do
    pipe_through [:browser, :require_authenticated_user]

    get "/year-in-review", YearInReviewController, :show

    live_session :require_authenticated_user,
      root_layout: {ZaimuTomoWeb.Layouts, :zaimutomo},
      layout: {ZaimuTomoWeb.Layouts, :workspace},
      on_mount: [{ZaimuTomoWeb.UserAuth, :require_authenticated}] do
      live "/", DashboardLive, :index
      live "/users/settings", UserLive.Settings, :edit
      live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email

      live "/accounts", FinancialAccountLive.Index, :index
      live "/accounts/:id", FinancialAccountLive.Show, :show

      live "/statements", StatementLive.Index, :index
      live "/statements/new", StatementLive.Index, :new
      live "/statements/:id", StatementLive.Show, :show

      live "/activity", ActivityLive.Index, :index

      live "/spending", SpendingLive.Index, :index
      live "/income", IncomeLive.Index, :index
      get "/payslips/:id/file", PayslipController, :file

      # preview/download must be regular browser GETs handled inside authenticated scope
      get "/documents/:id/preview", DocumentController, :preview
      get "/documents/:id/download", DocumentController, :download

      live "/inbox", InboxLive, :index
      live "/documents", DocumentLive.Index, :index
      live "/documents/new", DocumentLive.Form, :new
      live "/documents/:id", DocumentLive.Show, :show
      live "/documents/:id/edit", DocumentLive.Form, :edit

      # The invoice page at /documents/:id replaced the review pages; keep
      # old links and bookmarks working.
      get "/reviews", ReviewRedirectController, :index
      get "/reviews/:id", ReviewRedirectController, :show
      get "/reviews/:id/edit", ReviewRedirectController, :show

      live "/journal_entries", JournalEntryLive.Index, :index
      live "/journal_entries/:id", JournalEntryLive.Show, :show
    end

    post "/users/update-password", UserSessionController, :update_password
  end

  scope "/", ZaimuTomoWeb do
    pipe_through [:browser]

    live_session :current_user,
      on_mount: [{ZaimuTomoWeb.UserAuth, :mount_current_scope}] do
      live "/users/register", UserLive.Registration, :new
      live "/users/log-in", UserLive.Login, :new
      live "/users/log-in/:token", UserLive.Confirmation, :new
    end

    post "/users/log-in", UserSessionController, :create
    delete "/users/log-out", UserSessionController, :delete
  end
end
