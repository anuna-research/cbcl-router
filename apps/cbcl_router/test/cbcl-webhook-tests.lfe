;;;; Tests for cbcl-webhook — external webhook ingestion (SPEC-012 REQ-010,
;;;; CON-007, ADR-008). `rebar3 eunit` (crypto + parser).

(defmodule cbcl-webhook-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun parse! (b) (let ((`#(ok ,m) (cbcl-parser:parse-message b))) m))

(defun github-sig (secret body)
  (iolist_to_binary
    (list #"sha256="
          (binary:encode_hex (crypto:mac 'hmac 'sha256 secret body) 'lowercase))))

;;; --- webhook-source-config: server-side immutable mapping ---
(deftest test-source-lookup
  (application:set_env 'cbcl_router 'webhook_sources
    (map #"gh-ci" (map 'handle #"ci-bot" 'channel #"builds" 'secret #"s3cret")))
  (let ((`#(ok ,spec) (cbcl-webhook:source #"gh-ci")))
    (is-equal #"ci-bot" (maps:get 'handle spec))
    (is-equal #"builds" (maps:get 'channel spec)))
  (is-equal #(error unknown-source) (cbcl-webhook:source #"nope")))

;;; --- webhook-hmac-auth: GitHub X-Hub-Signature-256, constant-time ---
(deftest test-verify-hmac
  (let ((secret #"s3cret") (body #"{\"build\":\"green\"}"))
    (is      (cbcl-webhook:verify-hmac secret body (github-sig secret body)))
    ;; wrong secret / tampered body / bad header → reject (mints no message)
    (is-not  (cbcl-webhook:verify-hmac #"wrong" body (github-sig secret body)))
    (is-not  (cbcl-webhook:verify-hmac secret #"tampered" (github-sig secret body)))
    (is-not  (cbcl-webhook:verify-hmac secret body #"sha256=deadbeef"))))

;;; --- webhook-payload-bounds ---
(deftest test-within-bounds
  (is      (cbcl-webhook:within-bounds? #"small" 1024))
  (is-not  (cbcl-webhook:within-bounds? (binary:copy #"x" 2048) 1024)))

;;; --- webhook-on-behalf-mint: hub-signed-shaped on-behalf tell w/ provenance ---
(deftest test-mint-on-behalf
  (let* ((bytes (cbcl-webhook:mint #"ci-bot" #"builds" #"gh-ci#42" #"build green"))
         (msg   (parse! bytes))
         (params (maps:get 'params msg)))
    (is-equal #"builds"  (maps:get 'recipient msg))
    (is-equal #"tell"    (maps:get 'performative msg))
    (is-equal (tuple 'string #"build green") (maps:get 'content msg))
    (is-equal (tuple 'symbol #"untrusted-external") (maps:get #"provenance" params))
    (is-equal (tuple 'string #"gh-ci#42")    (maps:get #"on-behalf" params))))

;;; mint escapes adversarial payload text — no structure injection
(deftest test-mint-escapes-text
  (let* ((bytes (cbcl-webhook:mint #"b" #"c" #"r" #"x\") (evil @z \""))
         (msg   (parse! bytes)))
    ;; the whole thing remains a single string content, channel unchanged
    (is-equal #"c" (maps:get 'recipient msg))
    (is-equal 'simple-message (maps:get 'kind msg))))
