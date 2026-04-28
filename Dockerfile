# Multi-stage Dockerfile: build a prod release in stage 1, copy into
# a slim runtime in stage 2. Roughly matches the Elixir-on-Fly guide.

# ---------- builder ----------
FROM erlang:28-slim AS builder

# libsodium-dev + pkg-config: needed by enacl and the in-tree
# cbcl_ristretto NIF (apps/cbcl_router/c_src/cbcl_ristretto.c).
# Without these, the C compile of enacl_nif.c and cbcl_ristretto.c
# fails with `fatal error: 'sodium.h' file not found`.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates curl git \
        libsodium-dev pkg-config \
 && rm -rf /var/lib/apt/lists/*

# rebar3 single-binary install
RUN curl -fsSL https://s3.amazonaws.com/rebar3/rebar3 -o /usr/local/bin/rebar3 \
 && chmod +x /usr/local/bin/rebar3 \
 && rebar3 --version

WORKDIR /build

# Copy manifests first for better layer caching
COPY rebar.config rebar.lock* ./
COPY apps ./apps
COPY config ./config

# Fetch deps and build a production release
RUN rebar3 as prod release

# ---------- runtime ----------
FROM erlang:28-slim AS runtime

# Runtime needs:
#   libsodium23 — dlopen target of the enacl + cbcl_ristretto NIFs
#   libssl3     — used by transitive crypto code
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates libssl3 libsodium23 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --create-home --shell /bin/false cbcl

ENV LANG=C.UTF-8 \
    HOME=/home/cbcl \
    RELX_REPLACE_OS_VARS=true

WORKDIR /app

# Copy the compiled release from the builder
COPY --from=builder /build/_build/prod/rel/cbcl_router /app/
RUN chown -R cbcl:cbcl /app

USER cbcl

# Listener binds to 0.0.0.0:18080 via cowboy defaults; Fly exposes it
# on the public edge.
EXPOSE 18080

# Foreground start, as required by container orchestrators that expect
# PID 1 to be the supervised process.
ENTRYPOINT ["/app/bin/cbcl_router"]
CMD ["foreground"]
