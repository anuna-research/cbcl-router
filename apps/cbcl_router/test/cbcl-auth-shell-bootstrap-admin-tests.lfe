;;;; Bootstrap-admin unit tests (REQ-013, ADR-008).
;;;;
;;;; TEST-047: bootstrap-admin registered when CBCL_ADMIN_PUBKEY is valid
;;;; TEST-048: init fails when CBCL_ADMIN_PUBKEY is absent
;;;; TEST-049: bootstrap-admin re-registered on restart (idempotent / overwrites)
;;;; TEST-050: registered bootstrap-admin has capabilities=[admin]
;;;; TEST-051: revoke("bootstrap-admin") → {error, 'BOOTSTRAP_ADMIN_IRREVOCABLE'}

(defmodule cbcl-auth-shell-bootstrap-admin-tests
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

(defun random-pubkey-hex ()
  ;; Returns a 64-char uppercase hex string as an Erlang string (list).
  (binary_to_list (binary:encode_hex (crypto:strong_rand_bytes 32))))

;;; -----------------------------------------------------------------------
;;; TEST-047: bootstrap-admin registered when CBCL_ADMIN_PUBKEY is valid
;;; -----------------------------------------------------------------------

(deftest test-047-init-registers-bootstrap-admin
  (fresh)
  (let ((hex-key (random-pubkey-hex)))
    (os:putenv "CBCL_ADMIN_PUBKEY" hex-key)
    (is-equal 'ok (cbcl-auth-shell-bootstrap-admin:init))
    (let ((result (cbcl-auth-shell-registry:lookup #"bootstrap-admin")))
      (is-equal 'ok (element 1 result))
      (let ((entry (element 2 result)))
        (is-equal #"bootstrap-admin" (maps:get 'agent_id entry))
        (is-equal 'active            (maps:get 'status entry))
        (is-equal (list 'admin)      (maps:get 'capabilities entry))
        (is-equal #"system"          (maps:get 'enrolled_by entry))))))

;;; -----------------------------------------------------------------------
;;; TEST-048: init fails when CBCL_ADMIN_PUBKEY is absent
;;; -----------------------------------------------------------------------

(deftest test-048-init-fails-without-env-var
  (fresh)
  (os:unsetenv "CBCL_ADMIN_PUBKEY")
  (is-equal (tuple 'error 'cbcl_admin_pubkey_missing)
            (cbcl-auth-shell-bootstrap-admin:init)))

;;; -----------------------------------------------------------------------
;;; TEST-049: bootstrap-admin re-registered on restart (idempotent)
;;; -----------------------------------------------------------------------

(deftest test-049-reregistered-on-restart
  ;; Simulates two consecutive startups by calling init twice within the
  ;; same session.  The second call must succeed and overwrite the first
  ;; entry, reflecting the new env var value.
  (fresh)
  (let* ((pk1-hex (random-pubkey-hex))
         (pk2-hex (random-pubkey-hex)))
    ;; First startup
    (os:putenv "CBCL_ADMIN_PUBKEY" pk1-hex)
    (is-equal 'ok (cbcl-auth-shell-bootstrap-admin:init))
    ;; Second startup with a different key (simulates restart with new CBCL_ADMIN_PUBKEY)
    (os:putenv "CBCL_ADMIN_PUBKEY" pk2-hex)
    (is-equal 'ok (cbcl-auth-shell-bootstrap-admin:init))
    ;; Registry must hold the second key
    (let* ((entry   (element 2 (cbcl-auth-shell-registry:lookup #"bootstrap-admin")))
           (stored  (maps:get 'public_key entry))
           (pk2-bin (element 2 (cbcl-auth-shell-bootstrap-admin:decode-admin-pubkey pk2-hex))))
      (is-equal pk2-bin stored)
      (is-equal 'active (maps:get 'status entry)))))

;;; -----------------------------------------------------------------------
;;; TEST-050: registered bootstrap-admin has capabilities=[admin]
;;; -----------------------------------------------------------------------

(deftest test-050-bootstrap-admin-has-admin-capabilities
  ;; Verifies the capability that enables the admin chain:
  ;; bootstrap-admin → admin-2 → ... → agent (ADR-008).
  (fresh)
  (let ((hex-key (random-pubkey-hex)))
    (os:putenv "CBCL_ADMIN_PUBKEY" hex-key)
    (is-equal 'ok (cbcl-auth-shell-bootstrap-admin:init))
    (let ((entry (element 2 (cbcl-auth-shell-registry:lookup #"bootstrap-admin"))))
      (is-equal (list 'admin) (maps:get 'capabilities entry)))))

;;; -----------------------------------------------------------------------
;;; TEST-051: revoke("bootstrap-admin") → {error, 'BOOTSTRAP_ADMIN_IRREVOCABLE'}
;;; -----------------------------------------------------------------------

(deftest test-051-revoke-bootstrap-admin-is-irrevocable
  (fresh)
  (let ((hex-key (random-pubkey-hex)))
    (os:putenv "CBCL_ADMIN_PUBKEY" hex-key)
    (is-equal 'ok (cbcl-auth-shell-bootstrap-admin:init))
    ;; Revocation attempt must be rejected
    (is-equal (tuple 'error 'BOOTSTRAP_ADMIN_IRREVOCABLE)
              (cbcl-auth-shell-registry:revoke #"bootstrap-admin"))
    ;; Registry entry must be unchanged
    (let ((entry (element 2 (cbcl-auth-shell-registry:lookup #"bootstrap-admin"))))
      (is-equal 'active (maps:get 'status entry)))))
