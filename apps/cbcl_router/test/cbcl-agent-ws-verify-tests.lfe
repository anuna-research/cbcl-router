;;;; Integration tests for the cbcl-agent-ws signed-member verification seam
;;;; (verify-frame/2) — composes the pure policy core with REAL Ed25519 and the
;;;; REAL CBCL recipient parser. Discharges TEST-001's handler-seam behaviour and
;;;; the audience≡recipient binding (round-2 NB2) end-to-end. `rebar3 eunit`.

(defmodule cbcl-agent-ws-verify-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun keypair ()
  (cbcl-crypto-ed25519:keygen (binary:copy (binary 7) 32)))

;; sign an envelope over (hub_id, audience, seq, conn_nonce, payload)
(defun signed-wire (sk hub audience seq nonce payload)
  (let ((env (cbcl-signed-frame:envelope
               (cbcl-frame-verify:ds-tag) hub audience seq nonce payload)))
    (cbcl-signed-frame:encode seq payload (cbcl-crypto-ed25519:sign sk env))))

;;; a genuinely-signed ask, audience = the sigil-stripped recipient the parser
;;; yields ("bob"), is accepted; recipient surfaces and last_seq advances
(deftest test-verify-frame-accepts-real-signed-ask
  (let* ((`#(,pk ,sk) (keypair))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" pk))
         (wire (signed-wire sk #"hub-1" #"bob" 1 #"nonce-1" #"(ask @bob \"go\")"))
         (`#(ok ,frame ,nctx) (cbcl-agent-ws:verify-frame ctx wire)))
    (is-equal #"bob" (mref frame 'recipient))
    (is-equal 1      (mref nctx 'last_seq))))

;;; audience-divergence attack: signed claiming audience "bob" but the payload
;;; addresses @carol. The verifier reconstructs the envelope from the parser's
;;; recipient ("carol") ≠ the signed audience ("bob") → signature fails.
(deftest test-verify-frame-rejects-audience-divergence
  (let* ((`#(,pk ,sk) (keypair))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" pk))
         (wire (signed-wire sk #"hub-1" #"bob" 1 #"nonce-1" #"(ask @carol \"go\")")))
    (is-equal #(error bad-signature) (cbcl-agent-ws:verify-frame ctx wire))))

;;; replay of the same seq on the connection is rejected after one accept
(deftest test-verify-frame-rejects-replayed-seq
  (let* ((`#(,pk ,sk) (keypair))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" pk))
         (wire (signed-wire sk #"hub-1" #"bob" 1 #"nonce-1" #"(ask @bob \"go\")"))
         (`#(ok ,_f ,ctx1) (cbcl-agent-ws:verify-frame ctx wire)))
    (is-equal #(error stale-seq) (cbcl-agent-ws:verify-frame ctx1 wire))))
