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

;;; RFC 5869 HKDF-SHA256 with empty salt (→ 32 zero bytes) and L=32.
;;; OTP 28 has no crypto:hkdf/5; use crypto:mac/4 for the two HMAC steps.
(defun hkdf-sha256 (ikm info)
  (let* ((salt  (binary:copy #"\x00" 32))
         (prk   (crypto:mac 'hmac 'sha256 salt ikm))
         (input (erlang:iolist_to_binary (list info #"\x01"))))
    (crypto:mac 'hmac 'sha256 prk input)))

(defun derive-mnemonic-key (server-secret)
  (hkdf-sha256 server-secret #"cbcl-mnemonic-hmac-v1"))

(defun derive-audit-key (server-secret)
  (hkdf-sha256 server-secret #"cbcl-audit-chain-v1"))
