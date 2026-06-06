;;;; Unit tests for cbcl-frame-verify — the PURE inbound per-frame verification
;;;; policy core (SPEC-012 v0.5.2; REQ-001 (a)-(d), CON-001, CON-002, ADR-006).
;;;;
;;;; Pure: the Ed25519 verify and the CBCL recipient-extraction are INJECTED as
;;;; functions, so the policy (decode, seq monotonicity / replay, audience≡
;;;; recipient, hub_id binding via envelope reconstruction, signature check) is
;;;; testable without the enacl / cbcl_erl NIFs. The cbcl-agent-ws handler wires
;;;; the real verify (cbcl-crypto-ed25519) + parser in later glue.

(defmodule cbcl-frame-verify-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun base-ctx ()
  (map 'hub_id     #"hub-1"
       'conn_nonce #"nonce-abc"
       'pubkey     #"pk-32-bytes-placeholder........"
       'last_seq   0))

(defun a-payload () #"(ask @me (lang demo (do x)))")

;; build a wire frame with a dummy 64-byte signature (the injected verify-fn
;; decides validity, so the sig bytes are irrelevant to these policy tests)
(defun wire (seq payload)
  (cbcl-signed-frame:encode seq payload (binary:copy (binary 0) 64)))

(defun verify-ok ()   (lambda (_pk _env _sig) 'true))
(defun verify-bad ()  (lambda (_pk _env _sig) 'false))
(defun recipient-me () (lambda (_payload) #"@me"))

;;; -----------------------------------------------------------------------
;;; a valid frame (good sig, monotonic seq, recipient present) is accepted,
;;; returns the parsed frame, and advances last_seq
;;; -----------------------------------------------------------------------

(deftest test-accept-valid-frame
  (let ((`#(ok ,frame ,nctx)
         (cbcl-frame-verify:verify-inbound
           (base-ctx) (wire 1 (a-payload)) (verify-ok) (recipient-me))))
    (is-equal 1          (mref frame 'seq))
    (is-equal (a-payload) (mref frame 'payload))
    (is-equal #"@me"      (mref frame 'recipient))
    (is-equal 1          (mref nctx 'last_seq))))

;;; a frame whose signature does not verify is rejected
(deftest test-reject-bad-signature
  (is-equal #(error bad-signature)
            (cbcl-frame-verify:verify-inbound
              (base-ctx) (wire 1 (a-payload)) (verify-bad) (recipient-me))))

;;; a replayed / out-of-order frame (seq <= last_seq) is rejected before crypto
(deftest test-reject-stale-seq
  (let ((ctx (mset (base-ctx) 'last_seq 5)))
    (is-equal #(error stale-seq)
              (cbcl-frame-verify:verify-inbound
                ctx (wire 5 (a-payload)) (verify-ok) (recipient-me)))))

;;; a frame whose payload has no resolvable recipient is rejected (fail-closed)
(deftest test-reject-no-recipient
  (is-equal #(error no-recipient)
            (cbcl-frame-verify:verify-inbound
              (base-ctx) (wire 1 (a-payload)) (verify-ok)
              (lambda (_payload) 'undefined))))

;;; a malformed wire frame propagates the decode error
(deftest test-reject-malformed-wire
  (is-equal #(error short-header)
            (cbcl-frame-verify:verify-inbound
              (base-ctx) #"garbage" (verify-ok) (recipient-me))))

;;; two monotonically-increasing frames are accepted in sequence; last_seq tracks
(deftest test-accept-monotonic-sequence
  (let* ((`#(ok ,_f1 ,ctx1)
          (cbcl-frame-verify:verify-inbound
            (base-ctx) (wire 1 (a-payload)) (verify-ok) (recipient-me)))
         (`#(ok ,_f2 ,ctx2)
          (cbcl-frame-verify:verify-inbound
            ctx1 (wire 2 (a-payload)) (verify-ok) (recipient-me))))
    (is-equal 2 (mref ctx2 'last_seq))))
