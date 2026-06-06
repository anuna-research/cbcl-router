;;;; Tests for cbcl-lease — the pure exactly-once correlation/fencing decision
;;;; (SPEC-012 REQ-007, CON-003, ADR-007). A reply satisfies a receipt ONLY if
;;;; it matches the recorded (receipt, agent-id, pid) AND bears the current
;;;; fence, and only ONE reply may satisfy a receipt. On redispatch the fence is
;;;; bumped so the previous agent's late reply (stale fence) is rejected.

(defmodule cbcl-lease-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun a-lease () (cbcl-lease:new #"rcp-1" #"alice" 'pid-a 1))

;;; a reply matching receipt+agent+pid+current-fence is accepted
(deftest test-accept-matching
  (is-equal 'ok (cbcl-lease:accept? (a-lease) #"rcp-1" #"alice" 'pid-a 1)))

;;; mismatched receipt / agent / pid are each refused with a distinct reason
(deftest test-reject-wrong-receipt
  (is-equal #(error wrong-receipt)
            (cbcl-lease:accept? (a-lease) #"rcp-X" #"alice" 'pid-a 1)))

(deftest test-reject-wrong-agent
  (is-equal #(error wrong-agent)
            (cbcl-lease:accept? (a-lease) #"rcp-1" #"mallory" 'pid-a 1)))

(deftest test-reject-wrong-pid
  (is-equal #(error wrong-pid)
            (cbcl-lease:accept? (a-lease) #"rcp-1" #"alice" 'pid-b 1)))

;;; a reply bearing a stale fence (after redispatch bumped it) is rejected
(deftest test-reject-stale-fence
  (let ((bumped (cbcl-lease:bump (a-lease))))
    (is-equal 2 (cbcl-lease:fence bumped))
    (is-equal #(error stale-fence)
              (cbcl-lease:accept? bumped #"rcp-1" #"alice" 'pid-a 1))
    ;; the current (bumped) fence is accepted
    (is-equal 'ok (cbcl-lease:accept? bumped #"rcp-1" #"alice" 'pid-a 2))))

;;; only one reply may satisfy a receipt: after satisfy/1, a second is refused
(deftest test-only-one-satisfies
  (let ((done (cbcl-lease:satisfy (a-lease))))
    (is-equal #(error already-satisfied)
              (cbcl-lease:accept? done #"rcp-1" #"alice" 'pid-a 1))))
