import Config

# Only in tests, remove the complexity from the password hashing algorithm
config :bcrypt_elixir, :log_rounds, 1

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :zaimu_tomo, ZaimuTomo.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "localhost",
  port: String.to_integer(System.get_env("POSTGRES_PORT", "5432")),
  database: "zaimu_tomo_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Only the browser end-to-end suite (RUN_E2E=true, test/e2e) needs a real
# HTTP server; ordinary runs keep port 4002 free.
config :zaimu_tomo, ZaimuTomoWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "q7oULDVBxwa9mvcMKjGk9Kj0RZuT1e4dULrSheNjdlr0Wix+eWDL6c849rS9Oqyo",
  server: System.get_env("RUN_E2E") == "true"

# Browser end-to-end tests drive the app through Playwright (assets/node_modules).
# PW_TRACE / PW_SCREENSHOT record failures when CI reruns them with --failed.
config :phoenix_test,
  otp_app: :zaimu_tomo,
  playwright: [
    timeout: to_timeout(second: 5),
    trace: System.get_env("PW_TRACE") == "true",
    screenshot: System.get_env("PW_SCREENSHOT") == "true",
    ecto_sandbox_stop_owner_delay: 100
  ]

# In test we don't send emails
config :zaimu_tomo, ZaimuTomo.Mailer, adapter: Swoosh.Adapters.Test

config :zaimu_tomo, :storage, adapter: ZaimuTomo.Storage.Memory

# Oban jobs are enqueued and asserted explicitly in tests (Oban.Testing); no
# queue runs in the background during test.
config :zaimu_tomo, Oban, testing: :manual

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Hackney 4's default pool loses the Unix-socket transport used by
# Testcontainers and attempts DNS resolution of the Docker socket path.
config :hackney, :use_default_pool, false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Property tests (StreamData/ExUnitProperties): fewer generations locally for
# fast feedback, more in CI for thorough coverage. Properties that hit the
# database set an explicit lower `max_runs:` regardless, to bound CI time.
config :stream_data,
  max_runs: if(System.get_env("CI"), do: 200, else: 50)

# Show re-reads durable processing state on this interval; keep it short in tests.
config :zaimu_tomo, :processing_refresh_interval_ms, 20

# Avoid background DB queries from :telemetry_poller competing with the SQL
# sandbox in tests; operational measurements are invoked directly in tests.
config :zaimu_tomo, :telemetry_db_polling, false

# Keep automatic post-OCR document intelligence off by default in tests so
# invoice/OCR/E2E suites stay isolated unless a test explicitly enables it.
config :zaimu_tomo, :document_intelligence_enabled, false
