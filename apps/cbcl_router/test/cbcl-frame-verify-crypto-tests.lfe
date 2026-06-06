;;;; Integration tests: cbcl-frame-verify with REAL Ed25519 (cbcl-crypto-ed25519,
;;;; enacl NIF) injected as the verify-fn — discharges the crypto half of TEST-001
;;;; (a genuine signed frame is admitted; a forged/tampered/wrong-key frame is
;;;; rejected). Runs under `rebar3 eunit` (needs the enacl NIF), not the isolated
;;;; pure runner.

(defmodule cbcl-frame-verify-crypto-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun keypair ()
  (cbcl-crypto-ed25519:keygen (binary:copy (binary 7) 32)))

(defun real-verify ()
  (lambda (pk env sig) (cbcl-crypto-ed25519:verify pk env sig)))

(defun a-payload () #"(ask @me (lang demo (do x)))")
(defun recipient-fn () (lambda (_payload) #"@me"))

;; Build a genuinely-signed wire frame for the given ctx fields + seq + payload.
(defun signed-wire (sk hub-id conn-nonce seq recipient payload)
  (let* ((env (cbcl-signed-frame:envelope
                (cbcl-frame-verify:ds-tag) hub-id recipient seq conn-nonce payload))
         (sig (cbcl-crypto-ed25519:sign sk env)))
    (cbcl-signed-frame:encode seq payload sig)))

;;; -----------------------------------------------------------------------
;;; a genuinely-signed frame verifies and is accepted (TEST-001 positive)
;;; -----------------------------------------------------------------------

(deftest test-real-ed25519-accepts-genuine-frame
  (let* ((`#(,pk ,sk) (keypair))
         (ctx (map 'hub_id #"hub-1" 'conn_nonce #"nonce-1" 'pubkey pk 'last_seq 0))
         (wire (signed-wire sk #"hub-1" #"nonce-1" 1 #"@me" (a-payload)))
         (`#(ok ,frame ,_) (cbcl-frame-verify:verify-inbound
                             ctx wire (real-verify) (recipient-fn))))
    (is-equal 1 (mref frame 'seq))
    (is-equal (a-payload) (mref frame 'payload))))

;;; -----------------------------------------------------------------------
;;; a frame whose payload was tampered after signing is rejected (TEST-001 neg)
;;; -----------------------------------------------------------------------

(deftest test-real-ed25519-rejects-tampered-payload
  (let* ((`#(,pk ,sk) (keypair))
         (ctx (map 'hub_id #"hub-1" 'conn_nonce #"nonce-1" 'pubkey pk 'last_seq 0))
         ;; sign over the real payload, then splice a different payload (same length)
         (env (cbcl-signed-frame:envelope
                (cbcl-frame-verify:ds-tag) #"hub-1" #"@me" 1 #"nonce-1" (a-payload)))
         (sig (cbcl-crypto-ed25519:sign sk env))
         (forged-payload (binary:replace (a-payload) #"ask" #"ASK"))
         (wire (cbcl-signed-frame:encode 1 forged-payload sig)))
    (is-equal #(error bad-signature)
              (cbcl-frame-verify:verify-inbound ctx wire (real-verify) (recipient-fn)))))

;;; -----------------------------------------------------------------------
;;; a frame verified against the wrong public key is rejected (TEST-001 neg)
;;; -----------------------------------------------------------------------

(deftest test-real-ed25519-rejects-wrong-key
  (let* ((`#(,_pk ,sk)   (keypair))
         (`#(,other-pk ,_) (cbcl-crypto-ed25519:keygen (binary:copy (binary 8) 32)))
         (ctx (map 'hub_id #"hub-1" 'conn_nonce #"nonce-1" 'pubkey other-pk 'last_seq 0))
         (wire (signed-wire sk #"hub-1" #"nonce-1" 1 #"@me" (a-payload))))
    (is-equal #(error bad-signature)
              (cbcl-frame-verify:verify-inbound ctx wire (real-verify) (recipient-fn)))))

;;; -----------------------------------------------------------------------
;;; cross-context: a frame signed for hub-A is rejected on hub-B (envelope
;;; hub_id binding, ADR-006 / finding 2) — same key, different hub in ctx
;;; -----------------------------------------------------------------------

(deftest test-real-ed25519-rejects-cross-hub-replay
  (let* ((`#(,pk ,sk) (keypair))
         (ctx-b (map 'hub_id #"hub-B" 'conn_nonce #"nonce-1" 'pubkey pk 'last_seq 0))
         (wire-for-a (signed-wire sk #"hub-A" #"nonce-1" 1 #"@me" (a-payload))))
    (is-equal #(error bad-signature)
              (cbcl-frame-verify:verify-inbound ctx-b wire-for-a (real-verify) (recipient-fn)))))
