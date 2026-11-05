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
  hostname: "localhost",
  database: "sound_shelf_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Oban runs in manual mode during tests: jobs are inserted but never picked up, so an inserted
# job stays unexecuted until a test explicitly drains it.
config :sound_shelf, Oban, testing: :manual

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :sound_shelf, SoundShelfWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "EMJ1TAfN+9Uj4uAG3NQbgHvEnIDnetvZUQAgPg4+UISa0DWzpRo67MmAYKQJ8DEm",
  server: false

# A synthetic extension origin the request protection trusts in tests. The
# runtime configuration skips the variable in test, so a developer's
# environment never changes it.
config :sound_shelf, :trusted_extension_origins, [
  "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
]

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
