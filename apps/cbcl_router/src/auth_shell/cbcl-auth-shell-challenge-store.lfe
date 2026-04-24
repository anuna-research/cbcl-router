;;;; Effectful shell: issues and consumes Ed25519 auth challenges.
;;;; Mnesia-backed with short TTL; each nonce is single-use.
;;;;
;;;; issue(AgentId)           -> {ok, Nonce :: binary(32)} | {error, Reason}
;;;; consume(AgentId, Nonce)  -> {ok, consumed} | {error, Reason}

(defmodule cbcl-auth-shell-challenge-store
  (export
    (issue 1)
    (consume 2)))

(defun issue (_agent-id)
  ;; TODO: implement
  (error 'not_implemented))

(defun consume (_agent-id _nonce)
  ;; TODO: implement
  (error 'not_implemented))
