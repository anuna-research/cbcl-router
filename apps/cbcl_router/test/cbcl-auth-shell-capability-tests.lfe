;;;; Capability-enforcement unit tests (REQ-016, TEST-052..054).
;;;;
;;;; TEST-052: agent with capabilities=[admin] passes require_admin
;;;; TEST-053: agent with capabilities=[agent] (no admin) fails require_admin
;;;;           with {error, insufficient_capability}
;;;; TEST-054: agent whose admin capability was downgraded after token issuance
;;;;           fails require_admin on the next call — capabilities read fresh
;;;;           from the registry on every invocation (REQ-010a)

(defmodule cbcl-auth-shell-capability-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-keypair-started ()
  (case (erlang:whereis 'cbcl-auth-shell-router-keypair)
    ('undefined
     (application:set_env 'cbcl_router
                          'router_keypair_path
                          "/tmp/cbcl-test-capability-keypair.bin")
     (cbcl-auth-shell-router-keypair:start_link))
    (_ 'ok)))

(defun ensure-started ()
  (ensure-keypair-started)
  (case (erlang:whereis 'cbcl-auth-shell-session-token)
    ('undefined (cbcl-auth-shell-session-token:start_link))
    (_ 'ok))
  (case (erlang:whereis 'cbcl-auth-shell-registry)
    ('undefined (cbcl-auth-shell-registry:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-session-token:flush)
  (cbcl-auth-shell-registry:flush))

;;; -----------------------------------------------------------------------
;;; TEST-052: agent with admin capability passes require_admin
;;; -----------------------------------------------------------------------

(deftest test-052-admin-agent-passes-require-admin
  (fresh)
  (let* ((agent-id   #"admin-052")
         (public-key (crypto:strong_rand_bytes 32))
         (meta       (map 'capabilities (list 'admin)
                          'enrolled_by  #"bootstrap-admin")))
    (cbcl-auth-shell-registry:register agent-id public-key meta)
    (let* ((issued (cbcl-auth-shell-session-token:issue agent-id))
           (token  (maps:get 'token (element 2 issued)))
           (result (cbcl-auth-shell-capability:require_admin token)))
      (is-equal 'ok (element 1 result))
      (is-equal agent-id (element 2 result)))))

;;; -----------------------------------------------------------------------
;;; TEST-053: agent without admin capability fails with insufficient_capability
;;; -----------------------------------------------------------------------

(deftest test-053-non-admin-agent-fails-require-admin
  (fresh)
  (let* ((agent-id   #"agent-053")
         (public-key (crypto:strong_rand_bytes 32))
         (meta       (map 'capabilities (list 'agent)
                          'enrolled_by  #"bootstrap-admin")))
    (cbcl-auth-shell-registry:register agent-id public-key meta)
    (let* ((issued (cbcl-auth-shell-session-token:issue agent-id))
           (token  (maps:get 'token (element 2 issued))))
      (is-equal (tuple 'error 'insufficient_capability)
                (cbcl-auth-shell-capability:require_admin token)))))

;;; -----------------------------------------------------------------------
;;; TEST-054: downgraded admin loses capability on the next call
;;;           (capabilities read fresh from registry — REQ-010a)
;;; -----------------------------------------------------------------------

(deftest test-054-downgraded-admin-loses-capability
  (fresh)
  (let* ((agent-id   #"admin-demote-054")
         (public-key (crypto:strong_rand_bytes 32))
         (meta       (map 'capabilities (list 'admin)
                          'enrolled_by  #"bootstrap-admin")))
    ;; Register with admin capability
    (cbcl-auth-shell-registry:register agent-id public-key meta)
    (let* ((issued (cbcl-auth-shell-session-token:issue agent-id))
           (token  (maps:get 'token (element 2 issued))))
      ;; Token works while admin capability is held
      (is-equal 'ok
                (element 1 (cbcl-auth-shell-capability:require_admin token)))
      ;; Downgrade: re-register with empty capabilities (rotation=true)
      (cbcl-auth-shell-registry:register
        agent-id
        (crypto:strong_rand_bytes 32)
        (map 'rotation     'true
             'capabilities '()
             'enrolled_by  #"bootstrap-admin"))
      ;; Same token must now fail — registry read fresh on every call
      (is-equal (tuple 'error 'insufficient_capability)
                (cbcl-auth-shell-capability:require_admin token)))))
