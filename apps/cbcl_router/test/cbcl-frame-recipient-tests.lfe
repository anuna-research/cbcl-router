;;;; Tests for cbcl-frame-recipient — the recipient-fn for cbcl-frame-verify
;;;; (CON-002 v0.5.2 canonical per-performative recipient). Uses the real CBCL
;;;; parser (cbcl_erl NIF); runs under `rebar3 eunit`.

(defmodule cbcl-frame-recipient-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; tell/ask → the addressed handle (sigil stripped, matching the parser)
(deftest test-extract-tell-recipient
  (is-equal #"bob" (cbcl-frame-recipient:extract #"(tell @bob \"hi\")")))

(deftest test-extract-ask-recipient
  (is-equal #"carol" (cbcl-frame-recipient:extract #"(ask @carol \"q\")")))

;;; a dialect-wrapped message resolves to the inner message's recipient
(deftest test-extract-dialect-wrapped-recipient
  (is-equal #"bob"
            (cbcl-frame-recipient:extract #"(lang demo (ask @bob \"go\"))")))

;;; a meta message is addressed to the substrate (the hub/router)
(deftest test-extract-meta-targets-substrate
  (is-equal #"router"
            (cbcl-frame-recipient:extract #"(meta (subscribe (speak? foo)))")))

;;; a reply addressed to an explicit handle resolves to that handle
(deftest test-extract-reply-explicit-recipient
  (is-equal #"alice"
            (cbcl-frame-recipient:extract #"(reply @alice \"done\" :thread \"r-1\")")))

;;; a recipient-less terminal (reply) is hub-correlated → substrate audience
;;; (CON-002); it must NOT fail closed, else legitimate agent replies are dropped
(deftest test-extract-reply-without-recipient-targets-substrate
  (is-equal #"router"
            (cbcl-frame-recipient:extract #"(reply \"done\" :thread \"r-1\")")))

;;; an unparseable payload yields 'undefined so the caller fails closed
(deftest test-extract-unparseable-is-undefined
  (is-equal 'undefined (cbcl-frame-recipient:extract #"this is not cbcl (")))
