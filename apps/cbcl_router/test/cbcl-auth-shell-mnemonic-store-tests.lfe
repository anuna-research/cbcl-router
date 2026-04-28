;;;; Mnemonic-store unit tests (TEST-053..059).
;;;;
;;;; TEST-053: issue/3 returns {ok, 3-word phrase}
;;;; TEST-054: validate/2 returns {ok, pending} for a live entry
;;;; TEST-055: validate/2 returns {error, mnemonic_not_found} for unknown phrase
;;;; TEST-056: consume/2 returns {ok, consumed} for a pending entry
;;;; TEST-057: second consume/2 of same phrase returns {error, mnemonic_consumed}
;;;; TEST-058: revoke/1 transitions pending entries; consume returns mnemonic_revoked
;;;; TEST-059: negative TTL issues an already-expired entry; validate and consume reject it

(defmodule cbcl-auth-shell-mnemonic-store-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-auth-shell-server-secret)
    ('undefined (cbcl-auth-shell-server-secret:start_link))
    (_ 'ok))
  (case (erlang:whereis 'cbcl-auth-shell-mnemonic-store)
    ('undefined (cbcl-auth-shell-mnemonic-store:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-mnemonic-store:flush))

;;; -----------------------------------------------------------------------
;;; TEST-053: issue returns a 3-word phrase
;;; -----------------------------------------------------------------------

(deftest test-053-issue-returns-phrase
  (fresh)
  (let* ((agent-id #"agent-053")
         (result   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map))))
    (is-equal 'ok (element 1 result))
    (let ((phrase (element 2 result)))
      (is-equal 3 (length phrase)))))

;;; -----------------------------------------------------------------------
;;; TEST-054: validate returns {ok, pending} for a live entry
;;; -----------------------------------------------------------------------

(deftest test-054-validate-pending-entry
  (fresh)
  (let* ((agent-id #"agent-054")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (phrase   (element 2 issued)))
    (is-equal (tuple 'ok 'pending)
              (cbcl-auth-shell-mnemonic-store:validate agent-id phrase))))

;;; -----------------------------------------------------------------------
;;; TEST-055: validate returns mnemonic_not_found for an unknown phrase
;;; -----------------------------------------------------------------------

(deftest test-055-validate-unknown-phrase
  (fresh)
  (is-equal (tuple 'error 'mnemonic_not_found)
            (cbcl-auth-shell-mnemonic-store:validate
              #"nobody-055"
              (list "abandon" "abandon" "abandon"))))

;;; -----------------------------------------------------------------------
;;; TEST-056: consume returns {ok, #{status => consumed, rotation => Bool}}
;;; for a pending entry
;;; -----------------------------------------------------------------------

(deftest test-056-consume-returns-consumed
  (fresh)
  (let* ((agent-id #"agent-056")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (phrase   (element 2 issued)))
    (case (cbcl-auth-shell-mnemonic-store:consume agent-id phrase)
      ((tuple 'ok info)
        (is-equal 'consumed (maps:get 'status   info))
        (is-equal 'false    (maps:get 'rotation info)))
      (other (is-equal 'expected-ok-info other)))))

;;; -----------------------------------------------------------------------
;;; TEST-056b: consume of a rotation-flagged phrase returns rotation=true
;;; (regression for the registry rotation flow — without this, key rotation
;;; via /enroll always fails with already_registered).
;;; -----------------------------------------------------------------------

(deftest test-056b-consume-surfaces-rotation-flag
  (fresh)
  (let* ((agent-id #"agent-056b")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300
                     (map 'rotation 'true)))
         (phrase   (element 2 issued)))
    (case (cbcl-auth-shell-mnemonic-store:consume agent-id phrase)
      ((tuple 'ok info)
        (is-equal 'true (maps:get 'rotation info)))
      (other (is-equal 'expected-rotation-true other)))))

;;; -----------------------------------------------------------------------
;;; TEST-057: second consume of same phrase returns mnemonic_consumed
;;; -----------------------------------------------------------------------

(deftest test-057-consume-twice-returns-consumed-error
  (fresh)
  (let* ((agent-id #"agent-057")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (phrase   (element 2 issued)))
    (cbcl-auth-shell-mnemonic-store:consume agent-id phrase)
    (is-equal (tuple 'error 'mnemonic_consumed)
              (cbcl-auth-shell-mnemonic-store:consume agent-id phrase))))

;;; -----------------------------------------------------------------------
;;; TEST-058: revoke transitions pending entries; consume returns mnemonic_revoked
;;; -----------------------------------------------------------------------

(deftest test-058-revoke-blocks-consume
  (fresh)
  (let* ((agent-id #"agent-058")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (phrase   (element 2 issued)))
    (is-equal 'ok (cbcl-auth-shell-mnemonic-store:revoke agent-id))
    (is-equal (tuple 'error 'mnemonic_revoked)
              (cbcl-auth-shell-mnemonic-store:consume agent-id phrase))))

;;; -----------------------------------------------------------------------
;;; TEST-059: negative TTL issues an already-expired entry
;;; -----------------------------------------------------------------------

(deftest test-059-expired-entry-rejected
  (fresh)
  (let* ((agent-id #"agent-059")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id -1 (map)))
         (phrase   (element 2 issued)))
    (is-equal (tuple 'error 'mnemonic_expired)
              (cbcl-auth-shell-mnemonic-store:validate agent-id phrase))
    (is-equal (tuple 'error 'mnemonic_expired)
              (cbcl-auth-shell-mnemonic-store:consume agent-id phrase))))

;;; -----------------------------------------------------------------------
;;; Regression: capabilities round-trip from issue → consume so the
;;; enrollment shell can pass them to registry:register/3 (P1 review).
;;; -----------------------------------------------------------------------

(deftest test-mnemonic-issue-stores-capabilities
  (fresh)
  (let* ((agent-id #"agent-caps-test")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300
                     (map 'capabilities (list 'admin))))
         (phrase   (element 2 issued)))
    (case (cbcl-auth-shell-mnemonic-store:consume agent-id phrase)
      ((tuple 'ok info)
        (is-equal (list 'admin) (maps:get 'capabilities info)))
      (other (is-equal 'expected-admin-caps other)))))

;;; -----------------------------------------------------------------------
;;; Regression: revoke-rate-limited/1 marks pending phrases as
;;; 'rate_limit_revoked' so subsequent consume returns the distinct
;;; mnemonic_rate_limit_revoked error rather than allowing redemption
;;; once the limiter sliding window clears (P1 review).
;;; -----------------------------------------------------------------------

(deftest test-mnemonic-revoke-rate-limited
  (fresh)
  (let* ((agent-id #"agent-rl-revoke")
         (issued   (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (phrase   (element 2 issued)))
    (cbcl-auth-shell-mnemonic-store:revoke-rate-limited agent-id)
    (is-equal (tuple 'error 'mnemonic_rate_limit_revoked)
              (cbcl-auth-shell-mnemonic-store:consume agent-id phrase))))
