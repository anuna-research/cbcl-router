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

(defun derive-mnemonic-key (_server-secret)
  ;; TODO: implement HKDF-SHA256 with info = "cbcl-v1-mnemonic"
  (error 'not_implemented))

(defun derive-audit-key (_server-secret)
  ;; TODO: implement HKDF-SHA256 with info = "cbcl-v1-audit"
  (error 'not_implemented))
