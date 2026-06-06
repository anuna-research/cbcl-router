;;;; Tests for cbcl-nonce-store — single-use nonce replay defence (REQ-006).

(defmodule cbcl-nonce-store-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-nonce-store)
    ('undefined (cbcl-nonce-store:start_link) 'ok)
    (_pid 'ok)))

;; first claim of a nonce succeeds; an immediate re-claim is a replay; a
;; distinct nonce succeeds.
(deftest test-claim-then-replay
  (ensure-started)
  (let ((k (integer_to_binary (erlang:unique_integer (list 'positive)))))
    (is-equal 'ok     (cbcl-nonce-store:claim k))
    (is-equal 'replay (cbcl-nonce-store:claim k))
    (is-equal 'ok     (cbcl-nonce-store:claim
                        (integer_to_binary (erlang:unique_integer (list 'positive)))))))
