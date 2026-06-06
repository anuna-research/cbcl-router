;;;; Pure core: inbound per-frame verification policy (SPEC-012 v0.5.2; REQ-001
;;;; (a)-(d), CON-001, CON-002, ADR-006). No I/O.
;;;;
;;;; The Ed25519 verification and the CBCL recipient-extraction are injected as
;;;; functions so this policy is testable without NIFs and the verification
;;;; logic has a single home. cbcl-agent-ws supplies the real implementations
;;;; (cbcl-crypto-ed25519:verify and the parser) at the edge.
;;;;
;;;; verify-inbound(Ctx, Wire, VerifyFn, RecipientFn)
;;;;   Ctx        :: #{hub_id, conn_nonce, pubkey, last_seq}
;;;;   Wire       :: binary()  (len ‖ seq ‖ payload ‖ sig)
;;;;   VerifyFn   :: (PubKey, Envelope, Sig) -> boolean()
;;;;   RecipientFn:: (Payload) -> binary() | 'undefined'
;;;; -> {ok, #{seq, payload, sig, recipient}, NewCtx} | {error, Reason}

(defmodule cbcl-frame-verify
  (export
    (verify-inbound 4)
    (ds-tag 0)))

;; Protocol domain-separation tag bound into every signed envelope.
(defun ds-tag () #"cbcl-signed-member/v1")

(defun verify-inbound (ctx wire verify-fn recipient-fn)
  (case (cbcl-signed-frame:decode wire)
    (`#(ok ,decoded)
     (let* ((seq       (mref decoded 'seq))
            (payload   (mref decoded 'payload))
            (sig       (mref decoded 'sig))
            (recipient (funcall recipient-fn payload)))
       (cond
         ;; fail-closed: a frame with no resolvable recipient is rejected
         ;; (CON-002 v0.5.2) before any crypto work
         ((=:= recipient 'undefined)
          (tuple 'error 'no-recipient))
         ;; strict per-connection monotonicity rejects replay/reorder
         ;; (REQ-001 (b)/(c)) before the signature check. On in-order WS
         ;; delivery this high-water mark IS the bounded replay cache: any
         ;; duplicate or out-of-order seq (<= last_seq) is dropped, so no
         ;; separate (seq, conn_nonce) cache is needed.
         ((=< seq (mref ctx 'last_seq))
          (tuple 'error 'stale-seq))
         ('true
          (let ((envelope (cbcl-signed-frame:envelope
                            (ds-tag)
                            (mref ctx 'hub_id)
                            recipient
                            seq
                            (mref ctx 'conn_nonce)
                            payload)))
            (if (funcall verify-fn (mref ctx 'pubkey) envelope sig)
              (tuple 'ok
                     (map 'seq seq 'payload payload 'sig sig 'recipient recipient)
                     (mset ctx 'last_seq seq))
              (tuple 'error 'bad-signature)))))))
    (`#(error ,reason)
     (tuple 'error reason))))
