import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/sound_shelf start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :sound_shelf, SoundShelfWeb.Endpoint, server: true
end

config :sound_shelf, SoundShelfWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# The sha of the commit the deployment was built from, reported by the health
# endpoint. The image build supplies it through the COMMIT_SHA build
# argument; a build that did not name one reports "unknown".
commit_sha =
  case System.get_env("COMMIT_SHA") do
    sha when is_binary(sha) and byte_size(sha) > 0 -> sha
    _other -> "unknown"
  end

config :sound_shelf, :commit_sha, commit_sha

# Plug writes the temporary files of an upload into this directory, so it
# holds private media. The storage module refuses an upload whose path runs
# through a symbolic link, and the temporary directory of macOS does, so the
# directory is resolved before it is named. The application provisions the
# directory with private permissions before it serves a request.
#
# The operator names the directory with PLUG_TMPDIR. Production requires it,
# because the temporary directory of the system may be removed while the
# server runs.
unless System.get_env("PLUG_TMPDIR") do
  if config_env() == :prod do
    raise "PLUG_TMPDIR is required in production"
  else
    System.put_env("PLUG_TMPDIR", SoundShelf.UploadTempDir.default_path())
  end
end

storage_root = System.get_env("SOUND_SHELF_STORAGE_ROOT")
storage_limit = System.get_env("SOUND_SHELF_MAX_UPLOAD_BYTES", "1073741824")

storage_limit =
  case Integer.parse(storage_limit) do
    {value, ""} when value > 0 -> value
    _ -> raise "SOUND_SHELF_MAX_UPLOAD_BYTES must be a positive integer"
  end

storage_static_root = Path.expand("../priv/static", __DIR__)
storage_root_expanded = if storage_root, do: Path.expand(storage_root)

storage_root_relative_to_static =
  if storage_root_expanded, do: Path.relative_to(storage_root_expanded, storage_static_root)

storage_root_is_static =
  storage_root_relative_to_static == "." or
    (storage_root_relative_to_static != storage_root_expanded and
       not String.starts_with?(storage_root_relative_to_static, "../"))

if storage_root &&
     (Path.type(storage_root) != :absolute or storage_root_is_static) do
  raise "SOUND_SHELF_STORAGE_ROOT must be an absolute path outside priv/static"
end

if config_env() == :prod and is_nil(storage_root) do
  raise "SOUND_SHELF_STORAGE_ROOT is required in production"
end

config :sound_shelf, SoundShelf.Storage,
  root: storage_root && Path.expand(storage_root),
  max_upload_bytes: storage_limit

# The extension API accepts requests only from the extension origins the
# operator names. SOUND_SHELF_TRUSTED_EXTENSION_ORIGINS is a comma-separated
# list of complete origins, for example
# chrome-extension://<32-character-extension-id>. A missing or empty
# variable means an empty list: the API gate then denies every request. The
# deterministic test setting lives in config/test.exs instead.
if config_env() != :test do
  trusted_extension_origins =
    case System.get_env("SOUND_SHELF_TRUSTED_EXTENSION_ORIGINS") do
      nil ->
        []

      raw ->
        if String.trim(raw) == "" do
          []
        else
          raw
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.uniq()
          |> tap(fn entries ->
            unless Enum.all?(entries, &(&1 =~ ~r/\Achrome-extension:\/\/[a-p]{32}\z/)) do
              raise "SOUND_SHELF_TRUSTED_EXTENSION_ORIGINS must be a comma-separated list of complete chrome-extension:// origins"
            end
          end)
        end
    end

  config :sound_shelf, :trusted_extension_origins, trusted_extension_origins
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :sound_shelf, SoundShelfWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/sound_shelf_web/router\.ex$"E,
        ~r"lib/sound_shelf_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # The database connection uses TLS when DATABASE_SSL is "true". Postgrex
  # then verifies the certificate of the server and its hostname, so the
  # connection fails closed against a database with an untrusted or
  # mismatched certificate. A database on the private network of the same
  # machine sets DATABASE_SSL to "false" instead.
  database_ssl =
    case System.get_env("DATABASE_SSL", "true") do
      "true" -> true
      "false" -> false
      other -> raise "DATABASE_SSL must be true or false, got: #{inspect(other)}"
    end

  config :sound_shelf, SoundShelf.Repo,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    ssl: database_ssl,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host =
    System.get_env("PHX_HOST") ||
      raise """
      environment variable PHX_HOST is missing.
      It is the hostname the browser uses to reach the server.
      """

  # The scheme and the port of the browser. The defaults describe a server
  # that terminates TLS itself. A server behind a plain HTTP port sets
  # PHX_SCHEME to "http" and PHX_PORT to the published port.
  scheme = System.get_env("PHX_SCHEME") || "https"

  unless scheme in ["http", "https"] do
    raise "PHX_SCHEME must be http or https, got: #{inspect(scheme)}"
  end

  default_url_port = if scheme == "http", do: 80, else: 443

  url_port =
    case Integer.parse(System.get_env("PHX_PORT") || to_string(default_url_port)) do
      {value, ""} ->
        value

      _other ->
        raise "PHX_PORT must be a port number, got: #{inspect(System.get_env("PHX_PORT"))}"
    end

  # The address the server binds to. The default accepts the traffic of the
  # network of the machine.
  bind_ip =
    case :inet.parse_address(String.to_charlist(System.get_env("BIND_IP", "0.0.0.0"))) do
      {:ok, address} ->
        address

      {:error, _reason} ->
        raise "BIND_IP must be an IP address, got: #{inspect(System.get_env("BIND_IP"))}"
    end

  config :sound_shelf, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :sound_shelf, SoundShelfWeb.Endpoint,
    url: [host: host, port: url_port, scheme: scheme],
    http: [
      # Bind on the address of BIND_IP, so the server listens on the network
      # of the machine.
      ip: bind_ip
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :sound_shelf, SoundShelfWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :sound_shelf, SoundShelfWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :sound_shelf, SoundShelf.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://swoosh.hexdocs.pm/Swoosh.html#module-installation for details.
end
