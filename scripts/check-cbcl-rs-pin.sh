#!/usr/bin/env bash
# SPEC-008 REQ-004 enforcement: assert that the cbcl-rs SHA pinned in
# cbcl-rs.sha at the repo root agrees with the SHA referenced by the
# Dockerfile (ARG CBCL_RS_SHA=...). A divergence here means the dev/CI
# build and the Docker build can diverge on which cbcl-rs revision
# they consume — exactly the failure mode the SHA pin is meant to
# prevent.
#
# Run from the repo root:
#   scripts/check-cbcl-rs-pin.sh
#
# Exit 0 on agreement, non-zero otherwise. CI is expected to make this
# part of the required-status set.

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sha_file="${repo_root}/cbcl-rs.sha"
dockerfile="${repo_root}/Dockerfile"

if [[ ! -f "${sha_file}" ]]; then
    echo "check-cbcl-rs-pin: ${sha_file} not found." >&2
    exit 1
fi
if [[ ! -f "${dockerfile}" ]]; then
    echo "check-cbcl-rs-pin: ${dockerfile} not found." >&2
    exit 1
fi

file_sha="$(tr -d '[:space:]' <"${sha_file}")"
docker_sha="$(grep -E '^ARG[[:space:]]+CBCL_RS_SHA=' "${dockerfile}" \
              | head -n1 \
              | sed -E 's/^ARG[[:space:]]+CBCL_RS_SHA=([0-9a-f]+).*/\1/')"

if [[ -z "${docker_sha}" ]]; then
    echo "check-cbcl-rs-pin: could not extract ARG CBCL_RS_SHA from Dockerfile." >&2
    exit 1
fi

if [[ ! "${file_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "check-cbcl-rs-pin: ${sha_file} does not contain a 40-char SHA-1 hex." >&2
    exit 1
fi
if [[ ! "${docker_sha}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "check-cbcl-rs-pin: Dockerfile ARG CBCL_RS_SHA is not a 40-char SHA-1 hex (got '${docker_sha}')." >&2
    exit 1
fi

if [[ "${file_sha}" != "${docker_sha}" ]]; then
    echo "check-cbcl-rs-pin: MISMATCH" >&2
    echo "  cbcl-rs.sha  : ${file_sha}" >&2
    echo "  Dockerfile   : ${docker_sha}" >&2
    echo "  Bump both files to the same SHA when updating the cbcl-rs revision." >&2
    exit 1
fi

echo "check-cbcl-rs-pin: OK (${file_sha})"
