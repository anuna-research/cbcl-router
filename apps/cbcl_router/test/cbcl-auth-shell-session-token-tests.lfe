;;;; Session-token unit tests (TEST-060..065).
;;;;
;;;; TEST-060: issue/1 returns a binary token and a millisecond expiry timestamp
;;;; TEST-061: verify/1 accepts a freshly-issued token and returns correct claims
;;;; TEST-062: verify/1 rejects a token whose exp is in the past
;;;; TEST-063: revoke_by_jti/1 marks a single token as revoked; verify returns revoked
;;;; TEST-064: revoke_all_for_agent/1 revokes every token for the target agent
;;;;           while leaving tokens issued to other agents intact
;;;; TEST-065: verify/1 rejects a token with a tampered signature

(defmodule cbcl-auth-shell-session-token-tests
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
                          "/tmp/cbcl-test-session-token-keypair.bin")
     (cbcl-auth-shell-router-keypair:start_link))
    (_ 'ok)))

(defun ensure-started ()
  (ensure-keypair-started)
  (case (erlang:whereis 'cbcl-auth-shell-session-token)
    ('undefined (cbcl-auth-shell-session-token:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (application:unset_env 'cbcl_router 'session_token_ttl_seconds)
  (cbcl-auth-shell-session-token:flush))

;;; -----------------------------------------------------------------------
;;; TEST-060: issue returns a binary token and millisecond expiry
;;; -----------------------------------------------------------------------

(deftest test-060-issue-returns-token-and-expiry
  (fresh)
  (let* ((agent-id #"agent-060")
         (result   (cbcl-auth-shell-session-token:issue agent-id)))
    (is-equal 'ok (element 1 result))
    (let ((data (element 2 result)))
      ;; token must be a non-empty binary
      (is (is_binary (maps:get 'token data)))
      (is (> (byte_size (maps:get 'token data)) 0))
      ;; expires_at_ms must be in the future (now + ~3600s)
      (let ((exp-ms   (maps:get 'expires_at_ms data))
            (now-ms   (cbcl-auth-shell-clock:now-ms)))
        (is (> exp-ms now-ms))))))

;;; -----------------------------------------------------------------------
;;; TEST-061: verify accepts a freshly-issued token and returns correct claims
;;; -----------------------------------------------------------------------

(deftest test-061-verify-accepts-valid-token
  (fresh)
  (let* ((agent-id #"agent-061")
         (issued   (cbcl-auth-shell-session-token:issue agent-id))
         (token    (maps:get 'token (element 2 issued)))
         (result   (cbcl-auth-shell-session-token:verify token)))
    (is-equal 'ok (element 1 result))
    (let ((claims (element 2 result)))
      ;; sub must round-trip as the original agent_id
      (is-equal agent-id (maps:get 'agent_id claims))
      ;; exp must be a future Unix timestamp
      (is (> (maps:get 'exp claims) (cbcl-auth-shell-clock:now-unix)))
      ;; jti must be 16 bytes (UUIDv4)
      (is-equal 16 (byte_size (maps:get 'jti claims))))))

;;; -----------------------------------------------------------------------
;;; TEST-062: verify rejects a token whose exp is in the past
;;; -----------------------------------------------------------------------

(deftest test-062-verify-rejects-expired-token
  (fresh)
  ;; TTL of -1 s causes exp = now - 1, which is already in the past.
  (application:set_env 'cbcl_router 'session_token_ttl_seconds -1)
  (let* ((issued (cbcl-auth-shell-session-token:issue #"agent-062"))
         (token  (maps:get 'token (element 2 issued))))
    (is-equal (tuple 'error 'expired)
              (cbcl-auth-shell-session-token:verify token)))
  (application:unset_env 'cbcl_router 'session_token_ttl_seconds))

;;; -----------------------------------------------------------------------
;;; TEST-063: revoke_by_jti marks one token revoked; verify returns revoked
;;; -----------------------------------------------------------------------

(deftest test-063-revoke-by-jti-invalidates-token
  (fresh)
  (let* ((agent-id #"agent-063")
         (issued   (cbcl-auth-shell-session-token:issue agent-id))
         (token    (maps:get 'token (element 2 issued)))
         (verified (cbcl-auth-shell-session-token:verify token))
         (jti      (maps:get 'jti (element 2 verified))))
    ;; Before revocation the token is valid
    (is-equal 'ok (element 1 verified))
    ;; Revoke by jti
    (is-equal 'ok (cbcl-auth-shell-session-token:revoke_by_jti jti))
    ;; After revocation verify returns revoked
    (is-equal (tuple 'error 'revoked)
              (cbcl-auth-shell-session-token:verify token))
    ;; Second revoke_by_jti call is idempotent (still ok)
    (is-equal 'ok (cbcl-auth-shell-session-token:revoke_by_jti jti))))

;;; -----------------------------------------------------------------------
;;; TEST-064: revoke_all_for_agent revokes all tokens for target agent
;;;           and does not affect tokens for other agents
;;; -----------------------------------------------------------------------

(deftest test-064-revoke-all-for-agent
  (fresh)
  (let* ((agent-id    #"agent-064")
         (other-id    #"other-064")
         (r1          (cbcl-auth-shell-session-token:issue agent-id))
         (r2          (cbcl-auth-shell-session-token:issue agent-id))
         (r3          (cbcl-auth-shell-session-token:issue other-id))
         (t1          (maps:get 'token (element 2 r1)))
         (t2          (maps:get 'token (element 2 r2)))
         (t3          (maps:get 'token (element 2 r3))))
    ;; All tokens are valid before revocation
    (is-equal 'ok (element 1 (cbcl-auth-shell-session-token:verify t1)))
    (is-equal 'ok (element 1 (cbcl-auth-shell-session-token:verify t2)))
    (is-equal 'ok (element 1 (cbcl-auth-shell-session-token:verify t3)))
    ;; Revoke all tokens for agent-064
    (cbcl-auth-shell-session-token:revoke_all_for_agent agent-id)
    ;; agent-064's tokens are now revoked
    (is-equal (tuple 'error 'revoked)
              (cbcl-auth-shell-session-token:verify t1))
    (is-equal (tuple 'error 'revoked)
              (cbcl-auth-shell-session-token:verify t2))
    ;; other-064's token is unaffected
    (is-equal 'ok (element 1 (cbcl-auth-shell-session-token:verify t3)))))

;;; -----------------------------------------------------------------------
;;; TEST-065: verify rejects a token whose signature covers different claims
;;; -----------------------------------------------------------------------

(deftest test-065-verify-rejects-tampered-signature
  (fresh)
  (let* ((r1      (cbcl-auth-shell-session-token:issue #"agent-065"))
         (r2      (cbcl-auth-shell-session-token:issue #"other-065"))
         (tok1    (maps:get 'token (element 2 r1)))
         (tok2    (maps:get 'token (element 2 r2)))
         (p1      (binary:split tok1 #"." (list 'global)))
         (p2      (binary:split tok2 #"." (list 'global)))
         ;; Splice header+payload from tok1 with the signature from tok2.
         ;; The mismatched signature will not verify against tok1's claims.
         (bad-tok (erlang:iolist_to_binary
                    (list (lists:nth 1 p1) #"."
                          (lists:nth 2 p1) #"."
                          (lists:nth 3 p2)))))
    (is-equal (tuple 'error 'invalid_signature)
              (cbcl-auth-shell-session-token:verify bad-tok))))
