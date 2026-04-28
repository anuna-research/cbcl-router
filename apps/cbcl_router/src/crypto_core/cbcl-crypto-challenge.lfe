;;;; Pure core: constructs the signed auth challenge message.
;;;; Serialises nonce || timestamp || agent_id as canonical bytes.
;;;;
;;;; build(Nonce :: binary(32), Timestamp :: integer(), AgentId :: binary())
;;;;   -> Message :: binary()
;;;;
;;;; build-enrollment-pop(AgentId :: binary(), SessionKey :: binary(32))
;;;;   -> Message :: binary()

(defmodule cbcl-crypto-challenge
  (export
    (build 3)
    (build-enrollment-pop 2)))

(defun build (nonce timestamp agent-id)
  (let ((ts-bytes (binary (timestamp (size 64) big unsigned integer))))
    (erlang:iolist_to_binary (list nonce ts-bytes agent-id))))

(defun build-enrollment-pop (agent-id session-key)
  (let ((k-hash (crypto:hash 'sha256 session-key)))
    (erlang:iolist_to_binary (list #"cbcl-enrollment-pop" agent-id k-hash))))
