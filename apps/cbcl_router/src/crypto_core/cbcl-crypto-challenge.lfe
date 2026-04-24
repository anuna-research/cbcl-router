;;;; Pure core: constructs the signed auth challenge message.
;;;; Serialises nonce || timestamp || agent_id as canonical bytes.
;;;;
;;;; build(Nonce :: binary(32), Timestamp :: integer(), AgentId :: binary())
;;;;   -> Message :: binary()

(defmodule cbcl-crypto-challenge
  (export
    (build 3)))

(defun build (_nonce _timestamp _agent-id)
  ;; TODO: implement canonical serialisation
  (error 'not_implemented))
