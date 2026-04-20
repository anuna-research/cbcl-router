;;;; Parser unit tests.
;;;;
;;;; This is where the differential-testing-against-Lean-reference
;;;; harness goes. For now, just a few sanity cases that exercise
;;;; the minimum grammar.
;;;;
;;;; TODO(diff-testing):
;;;;   1. Port test vectors from ../cbcl-rs/test-vectors/
;;;;   2. Add PropEr property: ∀ bytes, cbcl-parser:parse(bytes) =
;;;;      cbcl-rs/Lean reference output (via port or Wasmex).
;;;;   3. Fuzz inputs and assert parse equivalence or equivalent
;;;;      error.

(defmodule cbcl-parser-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(deftest parse-empty-list
  (let ((result (cbcl-parser:parse #"()")))
    (is-equal (tuple 'ok '(list)) result)))

(deftest parse-symbol
  (let ((result (cbcl-parser:parse #"hello")))
    (is-equal (tuple 'ok (tuple 'symbol #"hello")) result)))

(deftest parse-string
  (let ((result (cbcl-parser:parse #"\"hi\"")))
    (is-equal (tuple 'ok (tuple 'string #"hi")) result)))

(deftest parse-integer
  (let ((result (cbcl-parser:parse #"42")))
    (is-equal (tuple 'ok (tuple 'integer 42)) result)))

(deftest parse-negative-integer
  (let ((result (cbcl-parser:parse #"-42")))
    (is-equal (tuple 'ok (tuple 'integer -42)) result)))

(deftest parse-keyword
  (let ((result (cbcl-parser:parse #":thread")))
    (is-equal (tuple 'ok (tuple 'keyword #"thread")) result)))

(deftest parse-recipient
  (let ((result (cbcl-parser:parse #"@router")))
    (is-equal (tuple 'ok (tuple 'recipient #"router")) result)))

(deftest parse-booleans
  (is-equal (tuple 'ok (tuple 'boolean 'true))  (cbcl-parser:parse #"#t"))
  (is-equal (tuple 'ok (tuple 'boolean 'false)) (cbcl-parser:parse #"#f")))

(deftest parse-simple-ask
  ;; (ask @router "run" :issue "PROJ-123")
  (let* ((bytes  #"(ask @router \"run\" :issue \"PROJ-123\")")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal #"ask" (maps:get 'performative msg))
       (is-equal #"router" (maps:get 'recipient msg)))
      (other
       (error 'parse-failed)))))

(deftest parse-dialect-message
  ;; (lang elf (ask @router "grep" :pattern "TODO"))
  (let* ((bytes  #"(lang elf (ask @router \"grep\" :pattern \"TODO\"))")
         (result (cbcl-parser:parse-message bytes)))
    (case result
      ((tuple 'ok msg)
       (is-equal #"elf" (maps:get 'dialect msg))
       (is-equal 'dialect-message (maps:get 'kind msg)))
      (_
       (error 'parse-failed)))))

(deftest parse-malformed-returns-error
  (let ((result (cbcl-parser:parse #"(unclosed")))
    (is (=/= 'ok (element 1 result)))))

;; PLACEHOLDER: differential test against cbcl-rs.
;; (deftest diff-against-cbcl-rs
;;   (let* ((vectors (read-test-vectors))
;;          (fails   (lists:filter #'diff-fails?/1 vectors)))
;;     (is-equal '() fails)))
