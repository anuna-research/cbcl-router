;;;; Effectful shell: pending-enrollment Mnesia table access.
;;;; Stores HMAC identities of issued enrollment phrases; CAS on consume.
;;;;
;;;; issue(AgentId, TTL, Opts) -> {ok, Mnemonic :: [string()]} | {error, Reason}
;;;; validate(AgentId, Phrase) -> {ok, pending} | {error, Reason}
;;;; consume(AgentId, Phrase) -> {ok, consumed} | {error, Reason}
;;;; revoke(AgentId)          -> ok | {error, Reason}

(defmodule cbcl-auth-shell-mnemonic-store
  (export
    (issue 3)
    (validate 2)
    (consume 2)
    (revoke 1)))

(defun issue (_agent-id _ttl _opts)
  ;; TODO: implement
  (error 'not_implemented))

(defun validate (_agent-id _phrase)
  ;; TODO: implement
  (error 'not_implemented))

(defun consume (_agent-id _phrase)
  ;; TODO: implement
  (error 'not_implemented))

(defun revoke (_agent-id)
  ;; TODO: implement
  (error 'not_implemented))
