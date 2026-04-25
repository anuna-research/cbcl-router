;;;; Rate-limiter unit tests (TEST-038..041).
;;;;
;;;; TEST-038: per-agent enroll_fail — 5 ok, 6th → cooldown
;;;; TEST-039: per-agent cooldown value is ~15 min; subsequent calls blocked
;;;; TEST-040: per-admin issue_mnemonic — 20 ok, 21st → rate_limited
;;;; TEST-041: system_enroll_fail — 101 ok, 102nd → rate_limited

(defmodule cbcl-auth-shell-rate-limiter-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-auth-shell-rate-limiter)
    ('undefined (cbcl-auth-shell-rate-limiter:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-rate-limiter:reset_all))

;;; -----------------------------------------------------------------------
;;; TEST-038: per-agent enroll_fail basic limit
;;; -----------------------------------------------------------------------

(deftest test-038-per-agent-enroll-fail-limit
  (fresh)
  (let ((agent #"agent-038"))
    (is-equal 'ok (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
    (is-equal 'ok (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
    (is-equal 'ok (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
    (is-equal 'ok (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
    (is-equal 'ok (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
    ;; 6th triggers cooldown
    (let ((result (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent)))
      (is (=:= 'error (element 1 result)))
      (is (=:= 'cooldown (element 1 (element 2 result)))))))

;;; -----------------------------------------------------------------------
;;; TEST-039: per-agent cooldown value correct; subsequent calls blocked
;;; -----------------------------------------------------------------------

(deftest test-039-per-agent-enroll-fail-cooldown-value
  (fresh)
  (let ((agent #"agent-039"))
    (lists:foreach
      (lambda (_) (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
      (lists:seq 1 5))
    (let* ((result   (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent))
           (until    (element 2 (element 2 result)))
           (now      (cbcl-auth-shell-clock:now-ms)))
      ;; Cooldown must be ~15 min (900 000 ms) from now, within 5 s tolerance
      (is (>= until (- (+ now 900000) 5000)))
      (is (=< until (+ (+ now 900000) 5000)))
      ;; All further calls stay blocked for the cooldown duration
      (let ((result2 (cbcl-auth-shell-rate-limiter:check_and_bump 'enroll_fail agent)))
        (is (=:= 'error (element 1 result2)))
        (is (=:= 'cooldown (element 1 (element 2 result2))))))))

;;; -----------------------------------------------------------------------
;;; TEST-040: per-admin issue_mnemonic default limit (20/hr)
;;; -----------------------------------------------------------------------

(deftest test-040-per-admin-issue-mnemonic-limit
  (fresh)
  (let ((admin #"admin-040"))
    (lists:foreach
      (lambda (_)
        (is-equal 'ok
                  (cbcl-auth-shell-rate-limiter:check_and_bump 'issue_mnemonic admin)))
      (lists:seq 1 20))
    ;; 21st is rate limited (no cooldown for this scope)
    (is-equal (tuple 'error 'rate_limited)
              (cbcl-auth-shell-rate-limiter:check_and_bump 'issue_mnemonic admin))))

;;; -----------------------------------------------------------------------
;;; TEST-041: system-wide enrollment failures (101/min)
;;; -----------------------------------------------------------------------

(deftest test-041-system-enroll-fail-limit
  (fresh)
  (lists:foreach
    (lambda (_)
      (is-equal 'ok
                (cbcl-auth-shell-rate-limiter:check_and_bump 'system_enroll_fail 'system)))
    (lists:seq 1 101))
  ;; 102nd is rate limited (no cooldown for this scope)
  (is-equal (tuple 'error 'rate_limited)
            (cbcl-auth-shell-rate-limiter:check_and_bump 'system_enroll_fail 'system)))
