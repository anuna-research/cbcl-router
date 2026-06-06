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

;;; an unsigned frame (all-zero signature bytes) is rejected (TEST-001 negative)
(deftest test-verify-frame-rejects-unsigned
  (let* ((`#(,pk ,_sk) (keypair))
         (ctx     (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" pk))
         (payload #"(ask @bob \"go\")")
         (wire    (cbcl-signed-frame:encode 1 payload (binary:copy (binary 0) 64))))
    (is-equal #(error bad-signature) (cbcl-agent-ws:verify-frame ctx wire))))

;;; replay of the same seq on the connection is rejected after one accept
(deftest test-verify-frame-rejects-replayed-seq
  (let* ((`#(,pk ,sk) (keypair))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" pk))
         (wire (signed-wire sk #"hub-1" #"bob" 1 #"nonce-1" #"(ask @bob \"go\")"))
         (`#(ok ,_f ,ctx1) (cbcl-agent-ws:verify-frame ctx wire)))
    (is-equal #(error stale-seq) (cbcl-agent-ws:verify-frame ctx1 wire))))

;;; websocket_init issues the conn_nonce frame to the client on connect
(deftest test-websocket-init-issues-nonce-frame
  (let* ((state (cbcl-agent-ws:initial-state #"hub-x" #"nonce-xyz"))
         (`#(,frames ,_st) (cbcl-agent-ws:websocket_init state)))
    (case frames
      ((cons (tuple 'binary bytes) _)
       (is (=/= 'nomatch (binary:match bytes (base64:encode #"nonce-xyz")))))
      (_ (error 'no-nonce-frame)))))

;;; a frame arriving before any hello (no key bound) is rejected, not handled
(deftest test-pre-hello-non-hello-frame-rejected
  (let* ((`#(,pk ,sk) (keypair))
         (state (cbcl-agent-ws:initial-state #"hub-1" #"nonce-1"))
         ;; a signed ask (not a hello) as the first frame → verify-hello sees a
         ;; non-hello payload → rejected; connection stays unauthed
         (wire  (signed-wire sk #"hub-1" #"bob" 1 #"nonce-1" #"(ask @bob \"go\")"))
         (`#(,frames ,st1) (cbcl-agent-ws:websocket_handle (tuple 'binary wire) state)))
    (is-equal 'false (mref st1 'authed))
    (case frames ((cons (tuple 'binary _) _) 'ok) (_ (error 'expected-error-frame)))))

;;; TEST-009 / REQ-009: the agent wire carries no challenge-response, session
;;; token, or bearer connection auth. Guard on the compiled handler source.
(deftest test-009-agent-wire-free-of-legacy-auth
  (let ((src (agent-ws-source)))
    (is-equal 'nomatch (binary:match src #"cbcl-auth:authenticate"))
    (is-equal 'nomatch (binary:match src #"cbcl-auth-shell-challenge-store:"))
    (is-equal 'nomatch (binary:match src #"cbcl-auth-shell-session-token:"))))

(defun agent-ws-source ()
  (let ((path (proplists:get_value 'source (cbcl-agent-ws:module_info 'compile))))
    (case (file:read_file path)
      ((tuple 'ok bin) bin)
      (other (error (tuple 'cannot-read-source path other))))))

;;; the server-issued conn_nonce is 128-bit and unique per call (REQ-001 (d))
(deftest test-gen-conn-nonce-128bit-unique
  (let ((n1 (cbcl-agent-ws:gen-conn-nonce))
        (n2 (cbcl-agent-ws:gen-conn-nonce)))
    (is-equal 16 (byte_size n1))
    (is-not-equal n1 n2)))

;; --- hello connect proof-of-possession (hello-key-binding) -----------------

(defun hello-payload (pk from)
  (iolist_to_binary
    (list #"(hello @router :from @" from #" :key \"" (base64:encode pk)
          #"\" :dialects (demo))")))

;; a signed hello wire frame (hello addresses @router → audience "router")
(defun signed-hello-wire (sk pk hub nonce seq from)
  (let* ((payload (hello-payload pk from))
         (env (cbcl-signed-frame:envelope
                (cbcl-frame-verify:ds-tag) hub #"router" seq nonce payload)))
    (cbcl-signed-frame:encode seq payload (cbcl-crypto-ed25519:sign sk env))))

;;; a genuine signed hello binds the advertised key into the context (connect-PoP)
(deftest test-verify-hello-binds-key
  (let* ((`#(,pk ,sk) (keypair))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" 'undefined))
         (wire (signed-hello-wire sk pk #"hub-1" #"nonce-1" 1 #"alice"))
         (`#(ok ,hf ,nctx) (cbcl-agent-ws:verify-hello ctx wire)))
    (is-equal pk      (mref hf 'pubkey))
    (is-equal #"alice" (mref hf 'agent-id))
    (is-equal pk      (mref nctx 'pubkey))     ; key now bound for later frames
    (is-equal 1       (mref nctx 'last_seq))))

;;; advertising a public key you do not hold (signed by a different key) fails
(deftest test-verify-hello-rejects-key-without-private-key
  (let* ((`#(,pk ,_sk)  (keypair))
         (`#(,_pk2 ,sk2) (cbcl-crypto-ed25519:keygen (binary:copy (binary 8) 32)))
         (ctx  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-1" 'undefined))
         ;; payload advertises pk, but the frame is signed by sk2
         (wire (signed-hello-wire sk2 pk #"hub-1" #"nonce-1" 1 #"alice")))
    (is-equal #(error bad-signature) (cbcl-agent-ws:verify-hello ctx wire))))

;;; a hello captured for one connection's nonce, replayed on another, fails
(deftest test-verify-hello-rejects-stale-conn-nonce
  (let* ((`#(,pk ,sk) (keypair))
         (ctx-b  (cbcl-agent-ws:new-conn-ctx #"hub-1" #"nonce-B" 'undefined))
         (wire-a (signed-hello-wire sk pk #"hub-1" #"nonce-A" 1 #"alice")))
    (is-equal #(error bad-signature) (cbcl-agent-ws:verify-hello ctx-b wire-a))))
