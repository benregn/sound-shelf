# The builder image carries Elixir and Erlang and compiles the release. The
# runner image carries the release, the media tools and nothing else.
#
# The two images use different Debian releases on purpose:
#
#   - The builder uses the newest published image that carries Elixir 1.20.4
#     and Erlang 29.0.6. It only builds the release.
#   - The runner uses Debian 14 ("forky"), because its FFmpeg package is the
#     first distribution package that offers the `stats_file` option of the
#     `loudnorm` filter, which the media pipeline of the application uses.
#     The release needs a standard C library that is at least as new as the
#     one of the builder, so it runs on the runner unchanged.
#
# Find builder and runner images on Docker Hub or on Hex's Build Server (Bob):
#
#   - https://bob.hex.pm/docker?repo=hexpm/elixir&os=debian&sort=elixir_version,erlang_version,os_version
#   - https://hub.docker.com/_/debian/tags
#
# We suggest Debian/Ubuntu instead of Alpine to avoid production
# compatibility issues (such as DNS resolution failures, and dynamically
# linked NIFs/precompiled binaries).
#
# For finding packages in Debian, search on https://packages.debian.org.

ARG ELIXIR_VERSION=1.20.4
ARG OTP_VERSION=29.0.6
ARG BUILDER_DEBIAN_VERSION=trixie-20261027-slim
ARG RUNNER_DEBIAN_VERSION=forky-20261027-slim

ARG BUILDER_IMAGE="docker.io/hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${BUILDER_DEBIAN_VERSION}"
ARG RUNNER_IMAGE="docker.io/debian:${RUNNER_DEBIAN_VERSION}"

FROM ${BUILDER_IMAGE} AS builder

# install build dependencies
RUN apt-get update \
  && apt-get install -y --no-install-recommends build-essential git \
  && rm -rf /var/lib/apt/lists/*

# prepare build dir
WORKDIR /app

# install hex + rebar
RUN mix local.hex --force \
  && mix local.rebar --force

# set build ENV
ENV MIX_ENV="prod"

# install mix dependencies
COPY mix.exs mix.lock ./
RUN mix deps.get --only $MIX_ENV
RUN mkdir config

# copy compile-time config files before we compile dependencies
# to ensure any relevant config change will trigger the dependencies
# to be re-compiled.
COPY config/config.exs config/${MIX_ENV}.exs config/
RUN mix deps.compile

RUN mix assets.setup

COPY priv priv

COPY lib lib

# Compile the release
RUN mix compile

COPY assets assets

# compile assets
RUN mix assets.deploy

# Changes to config/runtime.exs don't require recompiling the code
COPY config/runtime.exs config/

COPY rel rel
RUN mix release

# start a new build stage so that the final image will only contain
# the compiled release and other runtime necessities
FROM ${RUNNER_IMAGE} AS final

# The runtime needs the C++ runtime, OpenSSL, the terminal library and the
# certificates of the system for its TLS connections. FFmpeg and FFprobe are
# the media tools of the import pipeline, and curl answers the health check.
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
       libstdc++6 \
       openssl \
       libncurses6 \
       locales \
       ca-certificates \
       curl \
       ffmpeg \
  && rm -rf /var/lib/apt/lists/*

# Set the locale
RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen \
  && locale-gen

ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

# The Erlang port of the media tools starts its processes through the shell of
# the machine, so the shell is named.
ENV SHELL="/bin/sh"

# The application runs as a fixed unprivileged user. The same user owns the
# private directories of the media, because the application refuses a
# directory that another user owns.
ARG APP_UID=10001
ARG APP_GID=10001

RUN groupadd --gid "${APP_GID}" sound_shelf \
  && useradd --uid "${APP_UID}" --gid "${APP_GID}" --no-create-home --home-dir /app --shell /usr/sbin/nologin sound_shelf

# The library of the media and the temporary files of an upload live in
# private directories. A named volume keeps the ownership of the image when
# it is created empty.
RUN install -d -o "${APP_UID}" -g "${APP_GID}" -m 0700 \
      /var/lib/sound-shelf \
      /var/lib/sound-shelf/library \
      /var/lib/sound-shelf/uploads

WORKDIR "/app"

# set runner ENV
ENV MIX_ENV="prod"
ENV HOME="/app"

# The sha of the commit the release was built from. The health endpoint
# reports it, so a deployment can be checked against its source. The build
# supplies it as a build argument; a build that does not reports "unknown".
ARG COMMIT_SHA=unknown
ENV COMMIT_SHA="${COMMIT_SHA}"

# Only copy the final release from the build stage
COPY --from=builder --chown=${APP_UID}:${APP_GID} /app/_build/${MIX_ENV}/rel/sound_shelf ./

RUN chown "${APP_UID}:${APP_GID}" /app

USER ${APP_UID}:${APP_GID}

EXPOSE 4000

# The readiness probe of the container. It uses the port of the endpoint, so
# a deployment that changes PORT keeps a working probe. The answer of the
# endpoint is JSON, and only the status field decides the health.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD curl --fail --silent --max-time 5 "http://127.0.0.1:${PORT:-4000}/health" | grep -q '"status":"ok"' || exit 1

CMD ["/app/bin/server"]
