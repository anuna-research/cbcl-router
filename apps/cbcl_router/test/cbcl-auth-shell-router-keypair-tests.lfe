;;;; Router Ed25519 keypair lifecycle tests (TEST-058..059).
;;;;
;;;; TEST-058: Router generates keypair on first start and persists seed;
;;;;           public key is 32 bytes and stable across restarts
;;;; TEST-059: Sign/verify round-trip with router public key succeeds

(defmodule cbcl-auth-shell-router-keypair-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun temp-path ()
  (lists:flatten
    (io_lib:format "/tmp/cbcl-test-router-keypair-~w.bin"
                   (list (erlang:unique_integer '(positive))))))

(defun stop-if-running ()
  (case (erlang:whereis 'cbcl-auth-shell-router-keypair)
    ('undefined 'ok)
    (pid (gen_server:stop pid))))

;;; -----------------------------------------------------------------------
;;; TEST-058: generates and persists on first start; public key stable on restart
;;; -----------------------------------------------------------------------

(deftest test-058-generates-and-persists-on-first-start
  (let ((path (temp-path)))
    (stop-if-running)
    (application:set_env 'cbcl_router 'router_keypair_path path)
    ;; File must not exist before start
    (is-equal 'false (filelib:is_regular path))
    ;; Start: should generate fresh seed and persist it
    (cbcl-auth-shell-router-keypair:start_link)
    ;; Seed file must now exist with exactly 32 bytes
    (is-equal 'true (filelib:is_regular path))
    (let (((tuple 'ok data) (file:read_file path)))
      (is-equal 32 (byte_size data)))
    ;; Public key must be 32 bytes
    (let ((pub1 (cbcl-auth-shell-router-keypair:public-key)))
      (is-equal 32 (byte_size pub1))
      ;; Restart must yield the same public key (deterministic from persisted seed)
      (stop-if-running)
      (cbcl-auth-shell-router-keypair:start_link)
      (is-equal pub1 (cbcl-auth-shell-router-keypair:public-key)))
    ;; Cleanup
    (stop-if-running)
    (file:delete path)
    (application:unset_env 'cbcl_router 'router_keypair_path)))

;;; -----------------------------------------------------------------------
;;; TEST-059: sign/verify round-trip verifiable with router public key
;;; -----------------------------------------------------------------------

(deftest test-059-sign-verify-roundtrip
  (let ((path (temp-path)))
    (stop-if-running)
    (application:set_env 'cbcl_router 'router_keypair_path path)
    (cbcl-auth-shell-router-keypair:start_link)
    (let* ((msg #"cbcl-router-test-payload")
           (sig (cbcl-auth-shell-router-keypair:sign msg))
           (pub (cbcl-auth-shell-router-keypair:public-key)))
      ;; Signature must be 64 bytes
      (is-equal 64 (byte_size sig))
      ;; Verification with the router public key must succeed
      (is-equal 'true (cbcl-crypto-ed25519:verify pub msg sig))
      ;; A different message must not verify
      (is-equal 'false (cbcl-crypto-ed25519:verify pub #"other-message" sig)))
    ;; Cleanup
    (stop-if-running)
    (file:delete path)
    (application:unset_env 'cbcl_router 'router_keypair_path)))
