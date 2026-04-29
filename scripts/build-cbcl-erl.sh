#!/usr/bin/env bash
# Build the cbcl-erl NIF (cbcl-rs/crates/cbcl-erl) and install
# libcbcl_erl.so into apps/cbcl_router/priv/ for Erlang to dlopen via
# code:priv_dir/1 + erlang:load_nif/2.
#
# Resolution order for the cbcl-rs source tree:
#   1. $CBCL_RS_PATH                 (explicit override — used by Docker/CI)
#   2. ../cbcl-rs/                   (sibling checkout — local dev default)
#
# The pinned revision lives in cbcl-rs.sha at the repo root. In CI and
# Docker the clone is checked out at exactly that SHA, so the validation
# is strict; in dev a local checkout may sit ahead of or behind the pin
# and we only warn.
#
# Usage:
#   scripts/build-cbcl-erl.sh                    # release profile
#   scripts/build-cbcl-erl.sh debug              # debug profile (faster build)
#   CBCL_RS_PATH=/build/cbcl-rs scripts/build-cbcl-erl.sh
#
# Exit codes: non-zero on any unrecoverable error.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
profile="${1:-release}"
priv_dir="${repo_root}/apps/cbcl_router/priv"
sha_file="${repo_root}/cbcl-rs.sha"

if [[ ! -f "${sha_file}" ]]; then
    echo "build-cbcl-erl: ${sha_file} not found — required pin file." >&2
    exit 1
fi
expected_sha="$(tr -d '[:space:]' <"${sha_file}")"
if [[ ! "${expected_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "build-cbcl-erl: ${sha_file} does not contain a 40-char SHA-1 hex." >&2
    exit 1
fi

if [[ -n "${CBCL_RS_PATH:-}" ]]; then
    cbcl_rs_path="${CBCL_RS_PATH}"
    strict_pin=1
else
    cbcl_rs_path="${repo_root}/../cbcl-rs"
    strict_pin=0
fi

if [[ ! -f "${cbcl_rs_path}/Cargo.toml" ]]; then
    echo "build-cbcl-erl: cbcl-rs source not found at ${cbcl_rs_path}." >&2
    echo "  Set CBCL_RS_PATH to point at a checkout, or place a sibling" >&2
    echo "  ../cbcl-rs/ next to this repo." >&2
    exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "build-cbcl-erl: cargo not on PATH — install Rust toolchain (cbcl-rs/rust-toolchain.toml: stable)." >&2
    exit 1
fi

if command -v git >/dev/null 2>&1 && git -C "${cbcl_rs_path}" rev-parse HEAD >/dev/null 2>&1; then
    actual_sha="$(git -C "${cbcl_rs_path}" rev-parse HEAD)"
    if [[ "${actual_sha}" != "${expected_sha}" ]]; then
        if [[ "${strict_pin}" -eq 1 ]]; then
            echo "build-cbcl-erl: cbcl-rs HEAD ${actual_sha} != pinned ${expected_sha}." >&2
            echo "  CBCL_RS_PATH was set, so this is treated as a hard error." >&2
            exit 1
        fi
        echo "build-cbcl-erl: WARNING dev cbcl-rs HEAD ${actual_sha:0:12} != pin ${expected_sha:0:12} — proceeding anyway." >&2
    fi
fi

echo "build-cbcl-erl: cbcl-rs at ${cbcl_rs_path} (profile=${profile})"

cargo_args=(build -p cbcl-erl --manifest-path "${cbcl_rs_path}/Cargo.toml")
if [[ "${profile}" == "release" ]]; then
    cargo_args+=(--release)
elif [[ "${profile}" != "debug" ]]; then
    echo "build-cbcl-erl: profile must be 'release' or 'debug', got '${profile}'." >&2
    exit 1
fi
# Silence cbcl-erl's macOS warning — we handle the .dylib → .so copy below.
export CBCL_ERL_SUPPRESS_MACOS_WARNING=1
cargo "${cargo_args[@]}"

target_dir="${cbcl_rs_path}/target/${profile}"
case "$(uname -s)" in
    Darwin)
        # erlang:load_nif always appends .so — cargo emits .dylib on Darwin.
        # The cbcl-erl crate's build.rs already patches install_name to
        # @rpath/libcbcl_erl.so so a copy/symlink is sufficient.
        if [[ ! -f "${target_dir}/libcbcl_erl.dylib" ]]; then
            echo "build-cbcl-erl: expected ${target_dir}/libcbcl_erl.dylib, not found." >&2
            exit 1
        fi
        cp -f "${target_dir}/libcbcl_erl.dylib" "${target_dir}/libcbcl_erl.so"
        artefact="${target_dir}/libcbcl_erl.so"
        ;;
    Linux)
        if [[ ! -f "${target_dir}/libcbcl_erl.so" ]]; then
            echo "build-cbcl-erl: expected ${target_dir}/libcbcl_erl.so, not found." >&2
            exit 1
        fi
        artefact="${target_dir}/libcbcl_erl.so"
        ;;
    *)
        echo "build-cbcl-erl: unsupported platform '$(uname -s)' (Linux + Darwin only in v0.1.0)." >&2
        exit 1
        ;;
esac

mkdir -p "${priv_dir}"
cp -f "${artefact}" "${priv_dir}/libcbcl_erl.so"

echo "build-cbcl-erl: installed $(basename "${artefact}") -> ${priv_dir}/libcbcl_erl.so"
