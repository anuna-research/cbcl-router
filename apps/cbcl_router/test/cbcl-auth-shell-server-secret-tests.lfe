;;;; Server-secret lifecycle tests (TEST-055..057).
;;;;
;;;; TEST-055: Router generates server_secret on first start and persists it
;;;; TEST-056: Router loads existing server_secret on restart — no regeneration
;;;; TEST-057: Router refuses to start if server_secret cannot be loaded

(defmodule cbcl-auth-shell-server-secret-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun temp-path ()
  (lists:flatten
    (io_lib:format "/tmp/cbcl-test-secret-~w.bin"
                   (list (erlang:unique_integer '(positive))))))

(defun stop-if-running ()
  (case (erlang:whereis 'cbcl-auth-shell-server-secret)
    ('undefined 'ok)
    (pid (gen_server:stop pid))))

;;; -----------------------------------------------------------------------
;;; TEST-055: first start generates and persists server_secret
;;; -----------------------------------------------------------------------

(deftest test-055-generates-and-persists-on-first-start
  (let ((path (temp-path)))
    (stop-if-running)
    (application:set_env 'cbcl_router 'server_secret_path path)
    ;; File must not exist before start
    (is-equal 'false (filelib:is_regular path))
    ;; Start: should generate fresh secret and persist it
    (cbcl-auth-shell-server-secret:start_link)
    ;; File must now exist with exactly 32 bytes
    (is-equal 'true (filelib:is_regular path))
    (let (((tuple 'ok data) (file:read_file path)))
      (is-equal 32 (byte_size data)))
    ;; Cleanup
    (stop-if-running)
    (file:delete path)
    (application:unset_env 'cbcl_router 'server_secret_path)))

;;; -----------------------------------------------------------------------
;;; TEST-056: restart loads same secret — no regeneration
;;; -----------------------------------------------------------------------

(deftest test-056-loads-same-secret-on-restart
  (let ((path (temp-path)))
    (stop-if-running)
    (application:set_env 'cbcl_router 'server_secret_path path)
    ;; First start: generates secret and derives subkeys
    (cbcl-auth-shell-server-secret:start_link)
    (let ((km1 (cbcl-auth-shell-server-secret:k-mnemonic))
          (ka1 (cbcl-auth-shell-server-secret:k-audit)))
      ;; Stop and restart with same path
      (stop-if-running)
      (cbcl-auth-shell-server-secret:start_link)
      ;; Derived keys must be identical (same underlying secret)
      (is-equal km1 (cbcl-auth-shell-server-secret:k-mnemonic))
      (is-equal ka1 (cbcl-auth-shell-server-secret:k-audit)))
    ;; Cleanup
    (stop-if-running)
    (file:delete path)
    (application:unset_env 'cbcl_router 'server_secret_path)))

;;; -----------------------------------------------------------------------
;;; TEST-057: refuses to start if server_secret cannot be loaded
;;; -----------------------------------------------------------------------

(deftest test-057-refuses-start-on-bad-secret
  (let ((path (temp-path)))
    ;; Write invalid content (not 32 bytes) to simulate a corrupt store
    (file:write_file path #"bad")
    (stop-if-running)
    (application:set_env 'cbcl_router 'server_secret_path path)
    (let ((result (cbcl-auth-shell-server-secret:start_link)))
      ;; start_link must return {error, ...} — not {ok, Pid}
      (is-equal 'error (element 1 result)))
    ;; Cleanup
    (file:delete path)
    (application:unset_env 'cbcl_router 'server_secret_path)))
