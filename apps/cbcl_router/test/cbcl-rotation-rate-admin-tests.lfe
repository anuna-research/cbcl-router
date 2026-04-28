;;;; Integration tests for rotation, rate limiting, bootstrap admin and
;;;; capability enforcement (TEST-035..041, TEST-047..054).
;;;;
;;;; All scenarios drive the underlying gen_servers directly. HTTP-level
;;;; coverage of the same flows lives in tests-integration-e2e.

(defmodule cbcl-rotation-rate-admin-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Setup
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (lists:foreach
    (lambda (mod)
      (case (erlang:whereis mod)
        ('undefined (apply mod 'start_link '()))
        (_ 'ok)))
    '(cbcl-auth-shell-server-secret
      cbcl-auth-shell-router-keypair
      cbcl-auth-shell-mnemonic-store
      cbcl-auth-shell-registry
      cbcl-auth-shell-session-token
      cbcl-auth-shell-rate-limiter
      cbcl-auth-shell-audit-log)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-mnemonic-store:flush)
  (cbcl-auth-shell-registry:flush)
  (catch (cbcl-auth-shell-rate-limiter:reset_all)))

(defun new-keys ()
  (cbcl-crypto-ed25519:keygen (crypto:strong_rand_bytes 32)))

;;; -----------------------------------------------------------------------
;;; TEST-035: key rotation replaces the old key in the registry
;;; -----------------------------------------------------------------------

(deftest test-035-rotation-replaces-key
  (fresh)
  (let* ((agent-id     #"agent-035")
         (`#(,pk-1 ,_) (new-keys))
         (`#(,pk-2 ,_) (new-keys)))
    (cbcl-auth-shell-registry:register agent-id pk-1 (map))
    (cbcl-auth-shell-registry:register agent-id pk-2
      (map 'rotation 'true))
    (case (cbcl-auth-shell-registry:lookup agent-id)
      ((tuple 'ok rec)
        (is-equal pk-2 (maps:get 'public_key rec)))
      (other (is-equal 'expected-rotated-pk other)))))

;;; -----------------------------------------------------------------------
;;; TEST-036: register without rotation flag rejected when entry exists
;;; -----------------------------------------------------------------------

(deftest test-036-no-rotation-rejected
  (fresh)
  (let* ((agent-id     #"agent-036")
         (`#(,pk-1 ,_) (new-keys))
         (`#(,pk-2 ,_) (new-keys)))
    (cbcl-auth-shell-registry:register agent-id pk-1 (map))
    (case (cbcl-auth-shell-registry:register agent-id pk-2 (map))
      ((tuple 'error _) (is 'true))
      ;; If the existing impl allows overwrite without explicit flag this
      ;; remains a regression.
      (other (is-equal 'expected-rejection other)))))

;;; -----------------------------------------------------------------------
;;; TEST-038: per-key rate limiter triggers at threshold and recovers
;;; -----------------------------------------------------------------------

(deftest test-038-rate-limit-triggers
  (fresh)
  (let ((scope 'enroll_fail)
        (key   #"limit-test-038"))
    ;; Drive the limiter past its threshold and observe at least one
    ;; rate_limit_exceeded.  We don't depend on the exact threshold —
    ;; many calls in a tight loop will hit it for any sensible budget.
    (let ((results
            (lists:map
              (lambda (_) (cbcl-auth-shell-rate-limiter:check_and_bump scope key))
              (lists:seq 1 50))))
      ;; The limiter returns {error, rate_limited} OR {error, {cooldown, _}}
      ;; once the threshold is hit; either is evidence of the limit firing.
      (is (lists:any
            (lambda (r)
              (case r
                ((tuple 'error 'rate_limited)            'true)
                ((tuple 'error (tuple 'cooldown _))      'true)
                (_                                       'false)))
            results)))))

;;; -----------------------------------------------------------------------
;;; TEST-041: rate-limit reset re-allows the same key
;;; -----------------------------------------------------------------------

(deftest test-041-rate-limit-reset
  (fresh)
  (let ((scope 'enroll_fail)
        (key   #"reset-test-041"))
    ;; Saturate then reset; the very next call should not be rate-limited.
    (lists:foreach
      (lambda (_) (cbcl-auth-shell-rate-limiter:check_and_bump scope key))
      (lists:seq 1 50))
    (cbcl-auth-shell-rate-limiter:reset scope key)
    (case (cbcl-auth-shell-rate-limiter:check_and_bump scope key)
      ((tuple 'error 'rate_limited)
        (is-equal 'expected-allow-after-reset 'got-rate-limit))
      (_ (is 'true)))))

;;; -----------------------------------------------------------------------
;;; TEST-047: bootstrap-admin pubkey decoder accepts 64 hex chars
;;; -----------------------------------------------------------------------

(deftest test-047-bootstrap-admin-decode-valid
  (let ((hex-str (lists:duplicate 64 #\a)))
    (case (cbcl-auth-shell-bootstrap-admin:decode-admin-pubkey hex-str)
      ((tuple 'ok pk) (is-equal 32 (byte_size pk)))
      (other (is-equal 'expected-decode-ok other)))))

;;; -----------------------------------------------------------------------
;;; TEST-048: bootstrap-admin decoder rejects wrong-length input
;;; -----------------------------------------------------------------------

(deftest test-048-bootstrap-admin-decode-bad-length
  (case (cbcl-auth-shell-bootstrap-admin:decode-admin-pubkey "too-short")
    ((tuple 'error _) (is 'true))
    (other (is-equal 'expected-decode-error other))))

;;; -----------------------------------------------------------------------
;;; TEST-052: capability enforcement — non-admin token rejected
;;; -----------------------------------------------------------------------

(deftest test-052-capability-rejects-non-admin
  (fresh)
  (let* ((agent-id     #"agent-052")
         (`#(,pk ,_)   (new-keys)))
    ;; Register without admin capability.
    (cbcl-auth-shell-registry:register agent-id pk
      (map 'capabilities '(agent)))
    (let* ((`#(ok ,token-map) (cbcl-auth-shell-session-token:issue agent-id))
           (token (maps:get 'token token-map)))
      (case (cbcl-auth-shell-capability:require_admin token)
        ((tuple 'error 'insufficient_capability) (is 'true))
        (other (is-equal 'expected-insufficient-capability other))))))

;;; -----------------------------------------------------------------------
;;; TEST-053: capability downgrade propagates on next call.
;;; A token issued while admin remains cryptographically valid, but the
;;; next require_admin call after demotion must fail because the registry
;;; is consulted fresh per call (REQ-010a / OBS-005).
;;; -----------------------------------------------------------------------

(deftest test-053-capability-downgrade-propagates
  (fresh)
  (let* ((agent-id   #"agent-053")
         (`#(,pk ,_) (new-keys)))
    (cbcl-auth-shell-registry:register agent-id pk
      (map 'capabilities '(admin)))
    (let* ((`#(ok ,token-map) (cbcl-auth-shell-session-token:issue agent-id))
           (token (maps:get 'token token-map)))
      ;; First call — token holds admin and registry agrees.
      (case (cbcl-auth-shell-capability:require_admin token)
        ((tuple 'ok _) (is 'true))
        (other (is-equal 'expected-first-admin-ok other)))
      ;; Downgrade by re-registering without admin (rotation flag enables
      ;; in-place re-register in implementations that support it).
      (cbcl-auth-shell-registry:register agent-id pk
        (map 'capabilities '(agent) 'rotation 'true))
      ;; Second call — same token, registry now reports non-admin.
      (case (cbcl-auth-shell-capability:require_admin token)
        ((tuple 'error 'insufficient_capability) (is 'true))
        (other (is-equal 'expected-downgrade-to-bite other))))))

;;; -----------------------------------------------------------------------
;;; Regression: admin issue_mnemonic rate limit fires with the correct
;;; atom (was 'rate_limit_exceeded in the handler — the limiter actually
;;; returns 'rate_limited, so the handler matched nothing and rate
;;; limiting was silently disabled).
;;; -----------------------------------------------------------------------

(deftest test-admin-issue-mnemonic-rate-limit-fires
  (fresh)
  (let ((admin-id #"admin-rate-test"))
    ;; Default issue_mnemonic budget is 20/hr; saturate it.
    (lists:foreach
      (lambda (_)
        (cbcl-auth-shell-rate-limiter:check_and_bump 'issue_mnemonic admin-id))
      (lists:seq 1 25))
    ;; Next call must be one of the rate-limited shapes.
    (case (cbcl-auth-shell-rate-limiter:check_and_bump 'issue_mnemonic admin-id)
      ((tuple 'error 'rate_limited)             (is 'true))
      ((tuple 'error (tuple 'cooldown _))       (is 'true))
      (other (is-equal 'expected-rate-limited other)))))
