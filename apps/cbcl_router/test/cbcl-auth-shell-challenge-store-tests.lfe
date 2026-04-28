;;;; Challenge-store unit tests (TEST-042..045).
;;;;
;;;; TEST-042: issue/1 returns 16-byte UUIDv4 challenge_id and 32-byte nonce
;;;; TEST-043: consume/1 returns agent_id and nonce for a live challenge
;;;; TEST-044: consume/1 returns not_found for an unknown challenge_id
;;;; TEST-045: second consume/1 of same challenge_id returns not_found (single-use)

(defmodule cbcl-auth-shell-challenge-store-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-auth-shell-challenge-store)
    ('undefined (cbcl-auth-shell-challenge-store:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-challenge-store:flush))

;;; -----------------------------------------------------------------------
;;; TEST-042: issue returns correctly-shaped data
;;; -----------------------------------------------------------------------

(deftest test-042-issue-returns-challenge-id-and-nonce
  (fresh)
  (let* ((agent-id #"agent-042")
         (result   (cbcl-auth-shell-challenge-store:issue agent-id)))
    (is-equal 'ok (element 1 result))
    (let ((data (element 2 result))
          (now-ms (cbcl-auth-shell-clock:now-ms)))
      ;; challenge_id must be a 16-byte UUID v4 binary
      (is-equal 16 (byte_size (maps:get 'challenge_id data)))
      ;; nonce must be 32 bytes
      (is-equal 32 (byte_size (maps:get 'nonce data)))
      ;; expires_at_ms must be 60 ± 5 seconds in the future (REQ-008)
      (let ((exp (maps:get 'expires_at_ms data)))
        (is (and (> exp (+ now-ms 55000))
                 (< exp (+ now-ms 65000))))))))

;;; -----------------------------------------------------------------------
;;; TEST-043: consume returns agent_id and matching nonce
;;; -----------------------------------------------------------------------

(deftest test-043-consume-returns-challenge-data
  (fresh)
  (let* ((agent-id    #"agent-043")
         (issued      (cbcl-auth-shell-challenge-store:issue agent-id))
         (data        (element 2 issued))
         (cid         (maps:get 'challenge_id data))
         (issued-nonce (maps:get 'nonce data))
         (result      (cbcl-auth-shell-challenge-store:consume cid)))
    (is-equal 'ok (element 1 result))
    (let ((consumed (element 2 result)))
      (is-equal agent-id (maps:get 'agent_id consumed))
      (is-equal issued-nonce (maps:get 'nonce consumed)))))

;;; -----------------------------------------------------------------------
;;; TEST-044: consume of unknown id returns not_found
;;; -----------------------------------------------------------------------

(deftest test-044-consume-unknown-returns-not-found
  (fresh)
  (let ((fake-id (crypto:strong_rand_bytes 16)))
    (is-equal (tuple 'error 'not_found)
              (cbcl-auth-shell-challenge-store:consume fake-id))))

;;; -----------------------------------------------------------------------
;;; TEST-045: second consume returns not_found (single-use semantics)
;;; -----------------------------------------------------------------------

(deftest test-045-consume-twice-returns-not-found
  (fresh)
  (let* ((agent-id #"agent-045")
         (issued   (cbcl-auth-shell-challenge-store:issue agent-id))
         (cid      (maps:get 'challenge_id (element 2 issued))))
    ;; First consume succeeds
    (is-equal 'ok (element 1 (cbcl-auth-shell-challenge-store:consume cid)))
    ;; Second consume: entry is gone
    (is-equal (tuple 'error 'not_found)
              (cbcl-auth-shell-challenge-store:consume cid))))
