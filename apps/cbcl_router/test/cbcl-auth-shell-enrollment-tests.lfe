;;;; Unit tests for cbcl-auth-shell-enrollment dispatch logic.
;;;;
;;;; The full integration suite (TEST-009..018) lives in the
;;;; tests-enrollment-path task and exercises the handshake end-to-end
;;;; against real Mnesia + registry + audit-log. This file covers the
;;;; in-memory state-machine dispatch: init shape, frame routing, and
;;;; out-of-band protocol-violation handling.

(defmodule cbcl-auth-shell-enrollment-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; init returns the expected awaiting-init state
;;; -----------------------------------------------------------------------

(deftest test-enrollment-init-state
  (let ((s (cbcl-auth-shell-enrollment:init #"prod-test")))
    (is-equal #(awaiting-init #"prod-test") s)))

;;; -----------------------------------------------------------------------
;;; Initial state rejects non-init frames as PROTOCOL_VIOLATION
;;; -----------------------------------------------------------------------

(deftest test-enrollment-rejects-out-of-order-frame
  (let* ((s (cbcl-auth-shell-enrollment:init #"prod-test"))
         (bad-frame (map 'type 'agent_confirm 'mac_a (binary:copy (binary 0) 32)))
         (result (cbcl-auth-shell-enrollment:handle-frame s bad-frame)))
    (case result
      ((tuple 'error 'PROTOCOL_VIOLATION _) (is 'true))
      (other (is-equal 'expected-protocol-violation other)))))

;;; -----------------------------------------------------------------------
;;; Initial state rejects a frame missing required fields
;;; -----------------------------------------------------------------------

(deftest test-enrollment-rejects-malformed-init
  (let* ((s (cbcl-auth-shell-enrollment:init #"prod-test"))
         (bad-frame (map 'type 'spake2_init 'agent_id #"a"))
         (result (cbcl-auth-shell-enrollment:handle-frame s bad-frame)))
    (case result
      ((tuple 'error 'PROTOCOL_VIOLATION _) (is 'true))
      (other (is-equal 'expected-protocol-violation other)))))

;;; -----------------------------------------------------------------------
;;; close/1 is safe on every reachable state shape
;;; -----------------------------------------------------------------------

(deftest test-enrollment-close-safe-on-fresh
  (is-equal 'ok (cbcl-auth-shell-enrollment:close
                  (cbcl-auth-shell-enrollment:init #"prod-test"))))

(deftest test-enrollment-close-safe-on-bogus-state
  (is-equal 'ok (cbcl-auth-shell-enrollment:close (tuple 'unknown 'shape))))

;;; -----------------------------------------------------------------------
;;; Once a Session reaches awaiting-payload, sending a non-payload frame
;;; is rejected as PROTOCOL_VIOLATION (with no crash).
;;; -----------------------------------------------------------------------

(deftest test-enrollment-payload-state-rejects-non-payload
  (let* ((k     (binary:copy (binary 170) 32))
         (mac-b (binary:copy (binary 187) 32))
         (state (tuple 'awaiting-payload k mac-b #"agent-x" '("a" "a" "a")))
         (frame (map 'type 'agent_confirm 'mac_a (binary:copy (binary 0) 32))))
    (case (cbcl-auth-shell-enrollment:handle-frame state frame)
      ((tuple 'error 'PROTOCOL_VIOLATION _) (is 'true))
      (other (is-equal 'expected-protocol-violation other)))))
