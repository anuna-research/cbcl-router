#!/usr/bin/env bash
# Stub for cbcl-router keygen — generates a shared-secret credential.
#
# Emits to stdout:
#   KEY_ID=<key_id>
#   SECRET=shr_<key_id>.<base64-32-bytes>
#   HASH=$argon2id$v=19$...  (PLACEHOLDER — TODO: actually run argon2)
#
# Production behaviour: the operator copies HASH into their
# [[auth.shared_secret.keys]] entry and distributes SECRET to the
# agent. The plaintext SECRET is shown once and never persisted.

set -euo pipefail

KEY_ID="${1:-$(date +%s)}"
SECRET_BYTES=$(head -c 32 /dev/urandom | base64 | tr -d '=/+' | head -c 32)
SECRET="shr_${KEY_ID}.${SECRET_BYTES}"

# TODO(argon2): replace this placeholder with a real argon2id hash.
# argon2id -e -t 2 -m 19 -p 1 -l 32 <<< "$SECRET_BYTES"
HASH='$argon2id$v=19$m=19456,t=2,p=1$PLACEHOLDER-REPLACE-WITH-REAL-HASH'

cat <<EOF
KEY_ID=${KEY_ID}
SECRET=${SECRET}
HASH=${HASH}

# Add to config/sys.config:
#   {shared_secret_keys, [
#     {<<"${KEY_ID}">>, <<"${SECRET_BYTES}">>, <<"svc:${KEY_ID}">>,
#      [<<"ingress:submit">>]}
#   ]}
#
# Distribute SECRET to the agent out-of-band. Do not commit to git.
EOF
