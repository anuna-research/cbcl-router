;;;; Tests for cbcl-http-sig — HTTP Message Signatures (RFC 9421) verification for
;;;; the signed HTTP producer ingress (SPEC-012 REQ-006, CON-005), profiled to:
;;;; alg ed25519; covered components @method, @target-uri, content-digest;
;;;; signature params created/expires/keyid/nonce. Content digest per RFC 9530.

(defmodule cbcl-http-sig-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; content-digest: sha-256=:<base64(sha256(body))>: (RFC 9530), deterministic,
;;; and matches the body it was computed over (and not a tampered body).
(deftest test-content-digest-format-and-match
  (let ((d (cbcl-http-sig:content-digest #"hello world")))
    ;; structured-field shape: sha-256=:...:
    (is (=/= 'nomatch (binary:match d #"sha-256=:")))
    (is-equal d (cbcl-http-sig:content-digest #"hello world"))     ; deterministic
    (is      (cbcl-http-sig:digest-matches? d #"hello world"))
    (is-not  (cbcl-http-sig:digest-matches? d #"tampered"))))

;;; the idempotency token binds the client key to (keyid, content-digest): a
;;; client can't reuse its key across a different body or principal (CON-005).
(deftest test-idempotency-token-binding
  (let ((d1 (cbcl-http-sig:content-digest #"body-1"))
        (d2 (cbcl-http-sig:content-digest #"body-2")))
    ;; deterministic for the same (key, keyid, digest)
    (is-equal (cbcl-http-sig:idempotency-token #"k" #"alice" d1)
              (cbcl-http-sig:idempotency-token #"k" #"alice" d1))
    ;; a different body (digest) → different token (key not reusable across bodies)
    (is-not-equal (cbcl-http-sig:idempotency-token #"k" #"alice" d1)
                  (cbcl-http-sig:idempotency-token #"k" #"alice" d2))
    ;; a different principal (keyid) → different token
    (is-not-equal (cbcl-http-sig:idempotency-token #"k" #"alice" d1)
                  (cbcl-http-sig:idempotency-token #"k" #"bob"   d1))))

;;; the RFC 9421 signature base: one "name": value line per covered component,
;;; then "@signature-params": <params> with NO trailing newline.
(deftest test-signature-base
  (let* ((sp   #"(\"@method\" \"@target-uri\" \"content-digest\");created=1;keyid=\"k\"")
         (base (cbcl-http-sig:signature-base #"POST" #"https://h/ingress"
                                             #"sha-256=:abc:" sp)))
    (is-equal
      (iolist_to_binary
        (list #"\"@method\": POST\n"
              #"\"@target-uri\": https://h/ingress\n"
              #"\"content-digest\": sha-256=:abc:\n"
              #"\"@signature-params\": " sp))
      base)))
