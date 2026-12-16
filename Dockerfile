# syntax=docker/dockerfile:1

# Keep in sync with .agents/setup, mise.toml, and every .github/workflows/*.yml job.
# hexpm/elixir pins the exact OTP patch; the official elixir:*-otp-28 tag lags
# behind OTP security releases.
ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=28.5.0.10
ARG DEBIAN_VERSION=trixie-slim

ARG BUILDER_IMAGE=hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-trixie-20261123-slim@sha256:cbb56e2dbdb08989d6655e8a1c862d5fb735470c6a1fa1623545be655931c64f
ARG RUNNER_IMAGE=debian:${DEBIAN_VERSION}

FROM ${BUILDER_IMAGE} AS builder

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    build-essential git curl \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV=prod
ARG FORCE_SSL

COPY mix.exs mix.lock ./
COPY config config
RUN mix deps.get --only prod
RUN mix deps.compile

COPY priv priv
COPY lib lib
COPY assets assets
COPY rel rel

# Compile first so Phoenix LiveView can generate colocated hook modules
# imported by assets/js/app.js as phoenix-colocated/zaimu_tomo.
RUN mix compile
RUN mix assets.deploy
RUN mix release

FROM ${RUNNER_IMAGE} AS runner

RUN apt-get update -y && apt-get install -y --no-install-recommends \
    ca-certificates curl libstdc++6 openssl libncurses6 locales \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

ENV LANG=en_US.UTF-8 \
    LANGUAGE=en_US:en \
    LC_ALL=en_US.UTF-8 \
    MIX_ENV=prod \
    PHX_SERVER=true \
    PORT=4000

WORKDIR /app
RUN chown nobody /app
RUN mkdir -p /tmp/zaimu-tomo && chown nobody:root /tmp/zaimu-tomo && chmod 700 /tmp/zaimu-tomo

COPY --from=builder --chown=nobody:root /app/_build/prod/rel/zaimu_tomo ./
# Keep the legacy upload path for the migration release. Phase 5 removes it only
# after legacy bytes have been copied, verified, and restore-tested in RustFS.
RUN mkdir -p /app/lib/zaimu_tomo-0.1.0/priv/uploads && chown -R nobody:root /app/lib/zaimu_tomo-0.1.0/priv/uploads

USER nobody

EXPOSE 4000

# /health is served by ZaimuTomoWeb.HealthController on the public scope
# (no auth required). HEALTHCHECK does not do build-time variable
# substitution, so $PORT is expanded by the runtime shell and follows the
# container's actual PORT env var.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD curl -fsS "http://localhost:$PORT/health" > /dev/null || exit 1

CMD ["/app/bin/zaimu_tomo", "start"]
