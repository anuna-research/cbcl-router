;;;; Registry unit tests (TEST-046..052).
;;;;
;;;; TEST-046: register/3 returns {ok, enrolled} for a new agent
;;;; TEST-047: lookup/1 returns {ok, Entry} with correct fields after registration
;;;; TEST-048: lookup/1 returns {error, not_found} for unknown agent
;;;; TEST-049: register/3 rejects a second registration without rotation flag
;;;; TEST-050: register/3 with rotation=true replaces an active entry
;;;; TEST-051: revoke/1 returns ok; subsequent lookup shows revoked status
;;;; TEST-052: list/0 returns all registered entries

(defmodule cbcl-auth-shell-registry-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-auth-shell-registry)
    ('undefined (cbcl-auth-shell-registry:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-registry:flush))

;;; -----------------------------------------------------------------------
;;; TEST-046: register returns {ok, enrolled}
;;; -----------------------------------------------------------------------

(deftest test-046-register-returns-enrolled
  (fresh)
  (let ((agent-id   #"agent-046")
        (public-key (crypto:strong_rand_bytes 32)))
    (is-equal (tuple 'ok 'enrolled)
              (cbcl-auth-shell-registry:register agent-id public-key (map)))))

;;; -----------------------------------------------------------------------
;;; TEST-047: lookup returns entry with all required fields
;;; -----------------------------------------------------------------------

(deftest test-047-lookup-returns-entry
  (fresh)
  (let* ((agent-id   #"agent-047")
         (public-key (crypto:strong_rand_bytes 32))
         (caps       '(routing billing))
         (meta       (map 'capabilities caps 'enrolled_by #"admin-047")))
    (cbcl-auth-shell-registry:register agent-id public-key meta)
    (let ((result (cbcl-auth-shell-registry:lookup agent-id)))
      (is-equal 'ok (element 1 result))
      (let ((entry (element 2 result)))
        (is-equal agent-id   (maps:get 'agent_id entry))
        (is-equal public-key (maps:get 'public_key entry))
        (is-equal 'active    (maps:get 'status entry))
        (is-equal caps       (maps:get 'capabilities entry))
        (is-equal #"admin-047" (maps:get 'enrolled_by entry))))))

;;; -----------------------------------------------------------------------
;;; TEST-048: lookup of unknown agent returns not_found
;;; -----------------------------------------------------------------------

(deftest test-048-lookup-unknown-returns-not-found
  (fresh)
  (is-equal (tuple 'error 'not_found)
            (cbcl-auth-shell-registry:lookup #"nobody-048")))

;;; -----------------------------------------------------------------------
;;; TEST-049: duplicate register without rotation flag is rejected
;;; -----------------------------------------------------------------------

(deftest test-049-duplicate-register-rejected
  (fresh)
  (let ((agent-id #"agent-049")
        (pk1 (crypto:strong_rand_bytes 32))
        (pk2 (crypto:strong_rand_bytes 32)))
    (is-equal (tuple 'ok 'enrolled)
              (cbcl-auth-shell-registry:register agent-id pk1 (map)))
    (is-equal (tuple 'error 'already_registered)
              (cbcl-auth-shell-registry:register agent-id pk2 (map)))))

;;; -----------------------------------------------------------------------
;;; TEST-050: register with rotation=true replaces an active entry
;;; -----------------------------------------------------------------------

(deftest test-050-rotation-replaces-active-entry
  (fresh)
  (let* ((agent-id #"agent-050")
         (pk1 (crypto:strong_rand_bytes 32))
         (pk2 (crypto:strong_rand_bytes 32)))
    (cbcl-auth-shell-registry:register agent-id pk1 (map))
    (is-equal (tuple 'ok 'enrolled)
              (cbcl-auth-shell-registry:register agent-id pk2 (map 'rotation 'true)))
    (let ((entry (element 2 (cbcl-auth-shell-registry:lookup agent-id))))
      (is-equal pk2     (maps:get 'public_key entry))
      (is-equal 'active (maps:get 'status entry)))))

;;; -----------------------------------------------------------------------
;;; TEST-051: revoke sets status to revoked; cache entry is invalidated
;;; -----------------------------------------------------------------------

(deftest test-051-revoke-sets-status-revoked
  (fresh)
  (let ((agent-id   #"agent-051")
        (public-key (crypto:strong_rand_bytes 32)))
    (cbcl-auth-shell-registry:register agent-id public-key (map))
    (is-equal 'ok
              (cbcl-auth-shell-registry:revoke agent-id))
    ;; ETS cache was invalidated; lookup falls back to Mnesia
    (let ((result (cbcl-auth-shell-registry:lookup agent-id)))
      (is-equal 'ok      (element 1 result))
      (is-equal 'revoked (maps:get 'status (element 2 result))))))

;;; -----------------------------------------------------------------------
;;; TEST-052: list returns all registered entries
;;; -----------------------------------------------------------------------

(deftest test-052-list-returns-all-entries
  (fresh)
  (let ((ids (list #"list-a-052" #"list-b-052" #"list-c-052")))
    (lists:foreach
      (lambda (id)
        (cbcl-auth-shell-registry:register id (crypto:strong_rand_bytes 32) (map)))
      ids)
    (let* ((result  (cbcl-auth-shell-registry:list))
           (entries (element 2 result)))
      (is-equal 'ok (element 1 result))
      (is-equal 3 (length entries)))))
