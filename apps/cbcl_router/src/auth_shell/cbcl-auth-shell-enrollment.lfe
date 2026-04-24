;;;; Effectful shell: orchestrates the SPAKE2 enrollment handshake.
;;;; Handles network send/recv and timer management.
;;;; Delegates crypto computation to cbcl-crypto-spake2 and cbcl-crypto-aead.
;;;;
;;;; run(AgentId, Mnemonic, PublicKey, Conn) -> {ok, enrolled} | {error, Reason}

(defmodule cbcl-auth-shell-enrollment
  (export
    (run 4)))

(defun run (_agent-id _mnemonic _public-key _conn)
  ;; TODO: implement full SPAKE2 enrollment orchestration
  (error 'not_implemented))
