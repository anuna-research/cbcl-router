;;;; Tests for cbcl-authz:decide — the pure identity≠authorization decision
;;;; (SPEC-012 REQ-002, CON-006). A verified signature proves the agent holds a
;;;; key; authorization additionally requires the claimed agent-id to be enrolled
;;;; with THAT key, active, and granted the dialect. TOFU admission grants none
;;;; of this. Pure — runs under the isolated runner or rebar3 eunit.

(defmodule cbcl-authz-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun pk ()    #"pk-32-bytes-aaaaaaaaaaaaaaaaaaaa")
(defun other () #"pk-32-bytes-bbbbbbbbbbbbbbbbbbbb")

(defun entry (status caps)
  (tuple 'ok (map 'public_key (pk) 'status status 'capabilities caps)))

;;; an enrolled, active identity whose key matches and is granted the dialect
(deftest test-decide-authorized
  (is-equal 'ok
            (cbcl-authz:decide (entry 'active (list #"demo" #"chat")) (pk) #"demo")))

;;; a never-enrolled identity (TOFU) is refused — signature ≠ authorization
(deftest test-decide-unenrolled-refused
  (is-equal #(error unenrolled)
            (cbcl-authz:decide #(error not_found) (pk) #"demo")))

;;; a revoked/suspended enrolment is refused even with a matching key
(deftest test-decide-revoked-refused
  (is-equal #(error revoked)
            (cbcl-authz:decide (entry 'revoked (list #"demo")) (pk) #"demo")))

;;; the signing key must match the enrolled key (identity bound to the grant):
;;; a valid signature from a different key than enrolled is refused
(deftest test-decide-key-mismatch-refused
  (is-equal #(error key-mismatch)
            (cbcl-authz:decide (entry 'active (list #"demo")) (other) #"demo")))

;;; an enrolled, active, key-matching identity is still refused a dialect it was
;;; not granted (advertise/route only within the granted capability set)
(deftest test-decide-not-capable-refused
  (is-equal #(error not-capable)
            (cbcl-authz:decide (entry 'active (list #"chat")) (pk) #"demo")))
