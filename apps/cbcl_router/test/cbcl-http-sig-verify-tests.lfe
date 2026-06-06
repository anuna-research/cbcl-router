;;;; Integration tests for cbcl-http-sig:verify with REAL Ed25519 (RFC 9421
;;;; producer-ingress profile, SPEC-012 REQ-006/CON-005). `rebar3 eunit`.

(defmodule cbcl-http-sig-verify-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun kp () (cbcl-crypto-ed25519:keygen (binary:copy (binary 4) 32)))
(defun pkfn (pk) (lambda (_kid) (tuple 'ok pk)))
(defun body () #"(ask @r \"x\")")
(defun method () #"POST")
(defun target () #"https://cbcl-lfe.anuna.io/ingress/v1/messages")

;; a Signature-Input value covering the required components, valid 1000..2^40
(defun sig-input ()
  #"(\"@method\" \"@target-uri\" \"content-digest\");created=1000;expires=1099511627776;keyid=\"a\";nonce=\"n1\"")

(defun sign-input (sk digest si)
  (base64:encode (cbcl-crypto-ed25519:sign
                   sk (cbcl-http-sig:signature-base (method) (target) digest si))))

;;; a genuine, fresh, correctly-signed request verifies
(deftest test-verify-accepts-genuine
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (sigb64 (sign-input sk digest (sig-input))))
    (is-equal 'ok
              (cbcl-http-sig:verify (method) (target) digest (body)
                                    (sig-input) sigb64 (pkfn pk) 2000))))

;;; a tampered body (digest no longer matches the covered Content-Digest) fails
(deftest test-verify-rejects-tampered-body
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (sigb64 (sign-input sk digest (sig-input))))
    (is-equal #(error digest-mismatch)
              (cbcl-http-sig:verify (method) (target) digest #"(ask @r \"EVIL\")"
                                    (sig-input) sigb64 (pkfn pk) 2000))))

;;; an expired signature (now > expires) fails
(deftest test-verify-rejects-expired
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (sigb64 (sign-input sk digest (sig-input))))
    (is-equal #(error expired)
              (cbcl-http-sig:verify (method) (target) digest (body)
                                    (sig-input) sigb64 (pkfn pk) 1099511627777))))

;;; a signature from a different key fails
(deftest test-verify-rejects-wrong-key
  (let* ((`#(,_pk ,sk)   (kp))
         (`#(,other ,_s) (cbcl-crypto-ed25519:keygen (binary:copy (binary 9) 32)))
         (digest (cbcl-http-sig:content-digest (body)))
         (sigb64 (sign-input sk digest (sig-input))))
    (is-equal #(error bad-signature)
              (cbcl-http-sig:verify (method) (target) digest (body)
                                    (sig-input) sigb64 (pkfn other) 2000))))

;;; a Signature-Input that doesn't cover content-digest is refused (a client
;;; can't drop body coverage to swap the body)
(deftest test-verify-rejects-missing-coverage
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (weak   #"(\"@method\" \"@target-uri\");created=1000;keyid=\"a\";nonce=\"n1\"")
         (sigb64 (sign-input sk digest weak)))
    (is-equal #(error missing-component)
              (cbcl-http-sig:verify (method) (target) digest (body)
                                    weak sigb64 (pkfn pk) 2000))))

;;; a signature with no `expires` is refused (unbounded validity window)
(deftest test-verify-rejects-missing-expires
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (noexp  #"(\"@method\" \"@target-uri\" \"content-digest\");created=1000;keyid=\"a\";nonce=\"n1\"")
         (sigb64 (sign-input sk digest noexp)))
    (is-equal #(error malformed-sig-input)
              (cbcl-http-sig:verify (method) (target) digest (body)
                                    noexp sigb64 (pkfn pk) 2000))))

;;; authenticate-request parses labelled headers and returns the keyid principal
(deftest test-authenticate-request-accepts-and-returns-keyid
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (si-hdr (iolist_to_binary (list #"sig1=" (sig-input))))
         (sg-hdr (iolist_to_binary
                   (list #"sig1=:" (sign-input sk digest (sig-input)) #":"))))
    (is-equal #(ok #"a" #"n1")
              (cbcl-http-sig:authenticate-request (method) (target) si-hdr sg-hdr
                                                  digest (body) (pkfn pk) 2000))))

(deftest test-authenticate-request-rejects-tampered-body
  (let* ((`#(,pk ,sk) (kp))
         (digest (cbcl-http-sig:content-digest (body)))
         (si-hdr (iolist_to_binary (list #"sig1=" (sig-input))))
         (sg-hdr (iolist_to_binary
                   (list #"sig1=:" (sign-input sk digest (sig-input)) #":"))))
    (is-equal #(error digest-mismatch)
              (cbcl-http-sig:authenticate-request (method) (target) si-hdr sg-hdr
                                                  digest #"EVIL" (pkfn pk) 2000))))
