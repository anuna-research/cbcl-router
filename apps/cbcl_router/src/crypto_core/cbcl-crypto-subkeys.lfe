;;;; Pure core: derives k_mnemonic and k_audit from server_secret via
;;;; HKDF-SHA256 with versioned info strings (REQ-014).
;;;; Domain-separated: k_mnemonic and k_audit use distinct info values.
;;;;
;;;; derive_mnemonic_key(ServerSecret :: binary()) -> binary(32)
;;;; derive_audit_key(ServerSecret :: binary())    -> binary(32)

(defmodule cbcl-crypto-subkeys
  (export
    (derive-mnemonic-key 1)
    (derive-audit-key 1)))

(defun derive-mnemonic-key (server-secret)
  (crypto:hkdf 'sha256 server-secret #"" #"cbcl-mnemonic-hmac-v1" 32))

(defun derive-audit-key (server-secret)
  (crypto:hkdf 'sha256 server-secret #"" #"cbcl-audit-chain-v1" 32))
