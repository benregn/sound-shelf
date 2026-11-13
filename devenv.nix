{ pkgs, lib, config, ... }:

{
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

  # No dependency downloads or database changes just for entering the shell.
  scripts.project-setup.exec = ''
    set -euo pipefail
    cd "${config.devenv.root}"
    pnpm --dir extension install
    pnpm --dir extension exec lefthook install
    cd backend
    mix local.hex --force --if-missing
    mix local.rebar --force --if-missing
    mix setup
  '';

  enterTest = ''
    set -euo pipefail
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
