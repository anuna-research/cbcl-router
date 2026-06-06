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
