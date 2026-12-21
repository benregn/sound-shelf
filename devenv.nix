{ pkgs, lib, config, ... }:

let
  # The software-factory input is private; fetching it needs GitHub SSH access
  # that CI does not have. devenv.yaml inputs are fetched whenever the import
  # path is demanded, so the profile is imported only on machines that opted
  # in: bootstrap writes ~/.config/factory/config there. Everywhere else the
  # path thunk is never forced and nothing private is fetched.
  factoryLocked =
    let lock = builtins.fromJSON (builtins.readFile ./devenv.lock);
    in lock.nodes.software-factory.locked or null;
  factorySrc =
    if factoryLocked != null
       && builtins.pathExists "${builtins.getEnv "HOME"}/.config/factory/config"
    then builtins.fetchTree {
      type = "git";
      inherit (factoryLocked) url rev narHash;
    }
    else null;
  factorySrcOk =
    factorySrc != null && (builtins.tryEval (builtins.deepSeq factorySrc.outPath true)).success;
in
{
  imports = lib.optional factorySrcOk (factorySrc + "/profiles/factory/devenv.nix");

  # Tool versions are pinned by devenv.lock; keep Elixir and OTP paired.
  languages.elixir = {
    enable = true;
    package = pkgs.beam.packages.erlang_29.elixir_1_20;
  };
  languages.javascript = {
    enable = true;
    package = pkgs.nodejs_24;
    pnpm = {
      enable = true;
      package = pkgs.pnpm_12;
    };
  };

  packages = with pkgs; [
    git
    coreutils
    curl
    ffmpeg_8 # Includes ffprobe, libmp3lame, AAC and loudnorm.
    gnumake
    stdenv.cc
    pkg-config
  ] ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.inotify-tools ];

  env = {
    NODE_ENV = "development";
    MIX_OS_DEPS_COMPILE_PARTITION_COUNT = "3";
    PGUSER = "postgres";
    PGPASSWORD = "postgres"; # Local development only.
    PORT = toString config.processes.phoenix.ports.http.value;
    LIVE_DEBUGGER_PORT = toString config.processes.phoenix.ports.debugger.value;
    SOUND_SHELF_DEV_STORAGE_ROOT = lib.mkDefault "${config.devenv.state}/media";
    SOUND_SHELF_DEV_UPLOAD_ROOT = lib.mkDefault "${config.devenv.state}/uploads";
  };

  services.postgres = {
    enable = true;
    package = pkgs.postgresql_18;
    listen_addresses = "127.0.0.1";
    port = 5433;
    createDatabase = false; # mix setup / mix test own database creation.
    initdbArgs = [ "--username=postgres" "--locale=C" "--encoding=UTF8" ];
    initialScript = "ALTER ROLE postgres WITH PASSWORD 'postgres';";
    hbaConf = ''
      local all all trust
      host all all 127.0.0.1/32 scram-sha-256
    '';
  };

  # Start explicitly after project-setup; `devenv up` alone starts only Postgres.
  processes.phoenix = {
    start.enable = false;
    cwd = "${config.devenv.root}/backend";
    exec = "prepare-dev-storage && exec mix phx.server";
    ports.http.allocate = 4000;
    ports.debugger.allocate = 4007;
    after = [ "devenv:processes:postgres" ];
    ready.exec = ''curl --fail --silent "http://127.0.0.1:$PORT/health" >/dev/null'';
  };

  scripts.prepare-dev-storage.exec = ''
    exec bash "${config.devenv.root}/scripts/prepare-dev-storage.sh"
  '';

  # No dependency downloads or database changes just for entering the shell.
  scripts.project-setup.exec = ''
    set -euo pipefail
    cd "${config.devenv.root}"
    prepare-dev-storage
    pnpm --dir extension install --frozen-lockfile
    # .lefthookrc unsets DEVELOPER_DIR inside generated hooks: this shell points it
    # at a Nix Apple SDK without python3, where /usr/bin/python3 and xcrun loop.
    pnpm --dir extension exec lefthook install
    cd backend
    mix local.hex --force --if-missing
    mix local.rebar --force --if-missing
    mix setup
  '';

  scripts.project-check.exec = ''
    set -euo pipefail
    cd "${config.devenv.root}"
    project-setup
    pnpm --dir extension check
    pnpm --dir extension exec vitest run
    pnpm --dir extension build
    cd backend
    mix compile --warnings-as-errors
    mix assets.build
    mix ci
  '';

  # Optional factory profile (from the software-factory input). Project-owned
  # tasks delegate to the existing scripts; active only under
  # `devenv --profile factory`.
  #
  # `factory run` relocates the profile state dir outside the workspace via
  # symlink; prepare-dev-storage requires canonical paths, so the storage
  # roots point at the resolved external dir rather than through the link.
  # Mirrors FACTORY_EXTERNAL_STATE in the factory profile and `bin/factory`'s
  # relocation target ($FACTORY_STATE_DIR/devenv-state/<checkout-name>) — a
  # profile's env cannot be read back through config.env at this level.
  profiles.factory.module.env =
    let
      stateRoot =
        let override = builtins.getEnv "FACTORY_STATE_DIR";
        in if override != "" then override
           else "${builtins.getEnv "HOME"}/.local/state/factory";
      external = "${stateRoot}/devenv-state/${builtins.baseNameOf (toString config.devenv.root)}";
    in
    {
      SOUND_SHELF_DEV_STORAGE_ROOT = "${external}/media";
      SOUND_SHELF_DEV_UPLOAD_ROOT = "${external}/uploads";
    };
  profiles.factory.module.tasks = {
    "factory:prepare" = {
      description = "Install app dependencies and prepare disposable test data (idempotent, no secrets).";
      exec = "project-setup";
    };
    "factory:check" = {
      description = "Run the real project checks expected before a PR.";
      exec = "project-check";
    };
  };

  enterTest = ''
    set -euo pipefail
    bash "${config.devenv.root}/scripts/tests/prepare-dev-storage-test.sh"
    elixir --version
    erl -noshell -eval 'halt().'
    node --version
    pnpm --version
    make --version
    cc --version
    pkg-config --version
    ffmpeg -hide_banner -version
    ffprobe -hide_banner -version
    ffmpeg -hide_banner -encoders 2>/dev/null | grep libmp3lame >/dev/null
    ffmpeg -hide_banner -encoders 2>/dev/null | grep ' aac ' >/dev/null
    ffmpeg -hide_banner -filters 2>/dev/null | grep loudnorm >/dev/null
    psql -d postgres -v ON_ERROR_STOP=1 -c 'SELECT 1'
  '';
}
