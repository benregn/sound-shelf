import Config
config :ash, policies: [show_policy_breakdowns?: true], disable_async?: true

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :sound_shelf, SoundShelf.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("PGHOST", "localhost"),
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  database: "sound_shelf_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Oban runs in manual mode during tests: jobs are inserted but never picked up, so an inserted
# job stays unexecuted until a test explicitly drains it.
config :sound_shelf, Oban, testing: :manual
config :sound_shelf, :start_test_tmp, true

# The storage root for paths that cannot take one — the JSON:API HLS
# submission reserves on the configured root, so the test root lives in the
# configuration. Each test partition gets its own directory. It lives under
# the project tmp directory: the storage module refuses a root whose
# ancestors run through a symbolic link, which the system temporary
# directory does on macOS.
config :sound_shelf, SoundShelf.Storage,
  root: Path.expand("../tmp/test-storage-#{System.get_env("MIX_TEST_PARTITION") || "0"}", __DIR__)

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :sound_shelf, SoundShelfWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "EMJ1TAfN+9Uj4uAG3NQbgHvEnIDnetvZUQAgPg4+UISa0DWzpRo67MmAYKQJ8DEm",
  server: false

# In test we don't send emails
config :sound_shelf, SoundShelf.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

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

# The same controlled-provider seam as dev.exs, used only when an operator
# runs the manual browser checkpoint server in the test environment. The
# test suite itself never sets these variables: its boundary is `Req.Test`.
yoto_authorize_url = System.get_env("SOUND_SHELF_YOTO_DEV_AUTHORIZE_URL")
yoto_token_url = System.get_env("SOUND_SHELF_YOTO_DEV_TOKEN_URL")

if yoto_authorize_url || yoto_token_url do
  config :sound_shelf, SoundShelf.Yoto.Provider,
    authorize_url: yoto_authorize_url,
    token_url: yoto_token_url
end
