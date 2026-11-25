# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# These enable behaviors that will become the default in the next major
# version of Ash. Setting them now opts your application into the new
# behavior and ensures a seamless upgrade. See the backwards compatibility
# guide for an explanation of each setting:
# https://hexdocs.pm/ash/backwards-compatibility-config.html
config :ash,
  allow_forbidden_field_for_relationships_by_default: true,
  include_embedded_source_by_default?: false,
  show_keysets_for_all_actions?: false,
  default_page_type: :keyset,
  policies: [no_filter_static_forbidden_reads?: false],
  keep_read_action_loads_when_loading?: false,
  default_actions_require_atomic?: true,
  read_action_after_action_hooks_in_order?: true,
  bulk_actions_default_to_errors?: true,
  transaction_rollback_on_error?: true,
  redact_sensitive_values_in_errors?: true,
  default_string_length_count: :codepoints,
  infer_generic_action_reactors?: false,
  many_to_many_destroy_destination_on_match?: true,
  known_types: [AshPostgres.Timestamptz, AshPostgres.TimestamptzUsec]

config :spark,
  formatter: [
    remove_parens?: true,
    "Ash.Resource": [
      section_order: [
        :postgres,
        :resource,
        :code_interface,
        :actions,
        :policies,
        :pub_sub,
        :preparations,
        :changes,
        :validations,
        :multitenancy,
        :attributes,
        :relationships,
        :calculations,
        :aggregates,
        :identities
      ]
    ],
    "Ash.Domain": [section_order: [:resources, :policies, :authorization, :domain, :execution]]
  ]

config :sound_shelf,
  ecto_repos: [SoundShelf.Repo],
  generators: [timestamp_type: :utc_datetime]

config :sound_shelf,
  ash_domains: [SoundShelf.Library, SoundShelf.Yoto]

# Configure Oban for durable import jobs.
#
# One consumer drains the `imports` queue. Basic engine limits apply per node, so exactly one
# application instance may consume this queue.
#
# The lifeline service rescues jobs that are stuck `executing` after a node dies. The rescue is
# time-based, not proof that a worker stopped, so 24 hours stays well beyond the worker deadline.
config :sound_shelf, Oban,
  repo: SoundShelf.Repo,
  engine: Oban.Engines.Basic,
  queues: [imports: 1],
  lifeline: [rescue_after: {24, :hours}]

# Configure the endpoint
config :sound_shelf, SoundShelfWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: SoundShelfWeb.ErrorHTML, json: SoundShelfWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: SoundShelf.PubSub,
  live_view: [signing_salt: "iBpZ6h4C"]

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure Cinder
config :cinder, default_theme: "daisy_ui"

# Configure the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :sound_shelf, SoundShelf.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  sound_shelf: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.3",
  sound_shelf: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Request parameters that carry signed URLs must never reach request
# logs: playlist and cover URLs contain tokens that stay valid after the
# request completes. The OAuth fields join them for the same reason: the
# callback's code and state are single-use but secret until consumed, the
# verifier is the PKCE proof, the token fields are credentials, and the
# provider's error description is uncontrolled text. Phoenix's defaults
# are kept alongside them.
config :phoenix, :filter_parameters, [
  "password",
  "secret",
  "playlist_url",
  "source_url",
  "cover_image_url",
  "code",
  "state",
  "code_verifier",
  "access_token",
  "refresh_token",
  "error_description",
  "error_uri",
  "id_token"
]

# SQL query logs format bound parameters with inspect/1, and an accepted
# playlist URL is one of those parameters. ecto_sql offers no
# parameter-only suppression. Dev/test keep native query logging: supplied
# params — including signed URLs — render at debug level, so only
# synthetic values may reach them there. Production disables the default
# automatic query log in runtime.exs.

# The backend's own upload allowlist knows that an M4A file is an MP4
# container. The MIME library needs the same mapping, so the browser's file
# filter offers the accepted file types. The JSON:API type mapping is the
# documented AshJsonApi setup.
config :mime,
  extensions: %{"json" => "application/vnd.api+json"},
  types: %{
    "application/vnd.api+json" => ["json"],
    "audio/mp4" => ["m4a"]
  }

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
