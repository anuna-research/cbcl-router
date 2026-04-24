;;;; Effectful shell: agent public key registry backed by ETS + Mnesia.
;;;;
;;;; register(AgentId, PublicKey, Metadata) -> {ok, enrolled} | {error, Reason}
;;;; lookup(AgentId)                        -> {ok, Entry} | {error, not_found}
;;;; revoke(AgentId)                        -> ok | {error, Reason}
;;;; list()                                 -> {ok, [Entry]}

(defmodule cbcl-auth-shell-registry
  (export
    (register 3)
    (lookup 1)
    (revoke 1)
    (list 0)))

(defun register (_agent-id _public-key _metadata)
  ;; TODO: implement
  (error 'not_implemented))

(defun lookup (_agent-id)
  ;; TODO: implement
  (error 'not_implemented))

(defun revoke (_agent-id)
  ;; TODO: implement
  (error 'not_implemented))

(defun list ()
  ;; TODO: implement
  (error 'not_implemented))
