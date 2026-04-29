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
        build-essential \
        libsodium-dev pkg-config \
 && rm -rf /var/lib/apt/lists/*

# rebar3 single-binary install
RUN curl -fsSL https://s3.amazonaws.com/rebar3/rebar3 -o /usr/local/bin/rebar3 \
 && chmod +x /usr/local/bin/rebar3 \
 && rebar3 --version

# SPEC-008: Rust toolchain for the cbcl-erl NIF build. cbcl-rs's
# rust-toolchain.toml requests channel=stable, so a minimal default
# rustup install is sufficient.
RUN curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
      | sh -s -- -y --default-toolchain stable --profile minimal \
 && /root/.cargo/bin/rustc --version
ENV PATH="/root/.cargo/bin:${PATH}"

# enacl 1.2.1's NIF entry passes a wrong-typed unload fn; Debian trixie's
# GCC promotes -Wincompatible-pointer-types to an error by default. We're
# pinned to enacl 1.x (see rebar.config), so demote it to a warning.
ENV CFLAGS="-Wno-error=incompatible-pointer-types"

WORKDIR /build

# SPEC-008 REQ-004: pinned cbcl-rs revision. The SHA below MUST match
# cbcl-rs.sha at the repo root — a build-time check below enforces it.
ARG CBCL_RS_SHA=5bf1ae8546eb91c9c693e129468de2419f670536
ENV CBCL_RS_PATH=/build/cbcl-rs
RUN git clone --quiet https://codeberg.org/anuna/cbcl-rs.git "${CBCL_RS_PATH}" \
 && git -C "${CBCL_RS_PATH}" checkout --quiet "${CBCL_RS_SHA}"

# Copy manifests + the build script + the SHA pin first for better layer
# caching. The cbcl-rs.sha file gates the next RUN.
COPY rebar.config rebar.lock* cbcl-rs.sha ./
COPY scripts ./scripts
COPY apps ./apps
COPY config ./config

# Sanity check (REQ-004 enforcement): the Dockerfile's pinned ARG must
# match the cbcl-rs.sha file in the source tree. CI also runs a static
# version of this check via scripts/check-cbcl-rs-pin.sh.
RUN test "$(tr -d '[:space:]' < cbcl-rs.sha)" = "${CBCL_RS_SHA}" \
    || (echo "Dockerfile CBCL_RS_SHA != cbcl-rs.sha contents" >&2 && exit 1)

# Fetch deps and build a production release. The rebar3 pre_compile
# hook calls scripts/build-cbcl-erl.sh, which cargo-builds cbcl-erl
# against ${CBCL_RS_PATH} and installs libcbcl_erl.so into priv/. We
# strip the .so afterwards to keep the runtime image small (NFR-003).
RUN rebar3 as prod release \
 && find /build/_build/prod/rel/cbcl_router -name 'libcbcl_erl.so' \
        -exec strip --strip-unneeded {} \;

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
