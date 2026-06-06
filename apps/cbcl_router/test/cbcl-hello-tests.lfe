;;;; Tests for cbcl-hello — signed-member hello field extraction (SPEC-012
;;;; CON-001: `(hello @router :from @agent :key "<b64>" :dialects (...))`).
;;;; Uses the real parser; `rebar3 eunit`.

(defmodule cbcl-hello-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun a-pubkey ()
  (let ((`#(,pk ,_sk) (cbcl-crypto-ed25519:keygen (binary:copy (binary 7) 32))))
    pk))

(defun hello-payload (pk)
  (iolist_to_binary
    (list #"(hello @router :from @alice :key \"" (base64:encode pk)
          #"\" :dialects (demo chat))")))

(deftest test-fields-valid-hello
  (let* ((pk (a-pubkey))
         (`#(ok ,f) (cbcl-hello:fields (hello-payload pk))))
    (is-equal pk                     (mref f 'pubkey))
    (is-equal #"alice"               (mref f 'agent-id))
    (is-equal (list #"demo" #"chat") (mref f 'dialects))))

;;; a non-hello frame is rejected
(deftest test-fields-rejects-non-hello
  (is-equal #(error not-hello)
            (cbcl-hello:fields #"(tell @bob \"hi\")")))

;;; a hello without :key is rejected
(deftest test-fields-rejects-missing-key
  (is-equal #(error no-key)
            (cbcl-hello:fields #"(hello @router :from @alice)")))

;;; a hello whose :key is not a 32-byte Ed25519 pubkey is rejected
(deftest test-fields-rejects-bad-key
  (is-equal #(error bad-key)
            (cbcl-hello:fields #"(hello @router :from @alice :key \"AAA=\")")))
