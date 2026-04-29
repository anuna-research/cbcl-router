;;;; cbcl-parser facade tests.
;;;;
;;;; The module is now a thin wrapper over cbcl-erl (cbcl-rs/SPEC-009),
;;;; so these tests exercise only the public parse-message/1 contract:
;;;; LFE-shape output (recipient sigil-stripped, content tagged, params
;;;; in flat keyword form) and the strict-mode rejections that mirror
;;;; the historical LFE parser's behaviour. Vector-level conformance
;;;; against `cbcl-rs/test-vectors/` is covered separately by
;;;; cbcl-vector-diff:run-nif-conformance.

(defmodule cbcl-parser-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(deftest parse-simple-ask
  (let* ((bytes  #"(ask @router \"run\" :issue \"PROJ-123\")")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal #"ask"    (maps:get 'performative msg))
       (is-equal #"router" (maps:get 'recipient msg))
       (is-equal (tuple 'string #"run") (maps:get 'content msg))
       (is-equal (tuple 'string #"PROJ-123")
                 (maps:get #"issue" (maps:get 'params msg))))
      (_ (error 'parse-failed)))))

(deftest parse-dialect-message
  (let* ((bytes  #"(lang elf (ask @router \"grep\" :pattern \"TODO\"))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal 'dialect-message (maps:get 'kind msg))
       (is-equal #"elf"           (maps:get 'dialect msg)))
      (_ (error 'parse-failed)))))

(deftest parse-malformed-returns-error
  (let ((result (cbcl-parser:parse-message #"(unclosed")))
    (is (=/= 'ok (element 1 result)))))

(deftest strict-rejects-unknown-performative
  ;; cbcl-erl accepts custom performatives at the top level; the facade
  ;; post-validates so the contract matches the historical LFE strict
  ;; parser. (Lax mode via parse-message-lax/1 still accepts these.)
  (let ((result (cbcl-parser:parse-message #"(unknown-performative arg)")))
    (is-equal (tuple 'error 'unknown-performative) result)))

(deftest strict-rejects-tell-without-recipient
  (let ((result (cbcl-parser:parse-message #"(tell)")))
    (is-equal (tuple 'error 'missing-recipient) result)))

(deftest strict-rejects-bare-recipient
  ;; (tell bob ...) — `bob` is not @-prefixed, so it's parsed as content
  ;; rather than recipient; the recipient field is undefined and the
  ;; strict path rejects.
  (let ((result (cbcl-parser:parse-message #"(tell bob \"hello\")")))
    (is-equal (tuple 'error 'missing-recipient) result)))

(deftest lax-accepts-custom-performative
  (let ((result (cbcl-parser:parse-message-lax #"(custom-perf @x \"y\")")))
    (case result
      ((tuple 'ok msg)
       (is-equal #"custom-perf" (maps:get 'performative msg))
       (is-equal #"x"           (maps:get 'recipient msg)))
      (_ (error 'parse-failed)))))

(deftest signed-wrapper-translation
  (let* ((bytes  #"(signed \"sigblob\" (tell @bob \"hi\"))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal 'wrapped-message (maps:get 'kind msg))
       (is-equal #"signed"        (maps:get 'wrapper msg))
       (is-equal #"sigblob"       (maps:get 'signature msg)))
      (_ (error 'parse-failed)))))

(deftest with-limits-wrapper-translation
  ;; Regression: cbcl-erl emits the wrapper atom as `with_limits`
  ;; (underscore — rustler atoms can't contain hyphens). The facade
  ;; renders it back as the canonical hyphenated binary.
  (let* ((bytes  #"(with-limits :max-tokens 100 (tell @bob \"hi\"))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal #"with-limits"        (maps:get 'wrapper msg))
       (is-equal (tuple 'integer 100)
                 (maps:get #"max-tokens" (maps:get 'limits msg))))
      (_ (error 'parse-failed)))))

(deftest meta-define-translation
  (let* ((bytes  #"(meta (define my-dialect :base cbcl))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal 'meta-message (maps:get 'kind msg))
       (is-equal #"define"     (maps:get 'operation msg))
       (is-equal #"my-dialect" (maps:get 'dialect_name msg)))
      (_ (error 'parse-failed)))))

(deftest meta-query-translation
  (let* ((bytes  #"(meta (query (speak? my-dialect)))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal #"query"      (maps:get 'operation msg))
       (is-equal #"speak?"     (maps:get 'query_type msg))
       (is-equal #"my-dialect" (maps:get 'dialect_name msg)))
      (_ (error 'parse-failed)))))
