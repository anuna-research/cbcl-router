;;;; Pure core: SPAKE2 state machine (initiator and responder roles).
;;;; HKDF password derivation, transcript hash, MAC computation and verification.
;;;; No I/O. No shared state. Deterministic given inputs.
;;;;
;;;; init_initiator(Password) -> State
;;;; init_responder(Password) -> State
;;;; step(State, Msg)         -> {ok, OutMsg, NextState} | {ok, SessionKey}
;;;;                           | {error, Reason}

(defmodule cbcl-crypto-spake2
  (export
    (init-initiator 1)
    (init-responder 1)
    (step 2)))

(defun init-initiator (_password)
  ;; TODO: implement
  (error 'not_implemented))

(defun init-responder (_password)
  ;; TODO: implement
  (error 'not_implemented))

(defun step (_state _msg)
  ;; TODO: implement
  (error 'not_implemented))
