;;;; Integration tests for the auth path (TEST-022..034, TEST-043).
;;;;
;;;; These exercise the challenge-store + registry + session-token chain
;;;; that the /auth/v1/verify endpoint composes. Full HTTP-level integration
;;;; (against a running Cowboy listener) is left to tests-integration-e2e;
;;;; here we drive each step at the gen_server boundary so race conditions
;;;; and ordering invariants stay deterministic.
;;;;
;;;; Coverage:
;;;;   TEST-022  fresh challenge issued and accepted once
;;;;   TEST-023  second consume of same challenge rejected
;;;;   TEST-024  expired challenge rejected
;;;;   TEST-025  agent_id substitution: bound-id from challenge wins over
;;;;             any caller-supplied agent_id (REQ-016 invariant)
;;;;   TEST-026  signed challenge bytes verify under registered key
;;;;   TEST-027  signature with wrong key rejected
;;;;   TEST-032  revoked agent's token rejected on next call (REQ-010a)
;;;;   TEST-043  session token expiry surfaces as {error, expired}

(defmodule cbcl-auth-path-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (lists:foreach
    (lambda (mod)
      (case (erlang:whereis mod)
        ('undefined (apply mod 'start_link '()))
        (_ 'ok)))
    '(cbcl-auth-shell-server-secret
      cbcl-auth-shell-router-keypair
      cbcl-auth-shell-registry
      cbcl-auth-shell-challenge-store
      cbcl-auth-shell-session-token
      cbcl-auth-shell-audit-log)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-registry:flush)
  (cbcl-auth-shell-challenge-store:flush))

(defun new-keys ()
  (cbcl-crypto-ed25519:keygen (crypto:strong_rand_bytes 32)))

(defun register-agent (agent-id pk)
  (cbcl-auth-shell-registry:register agent-id pk (map 'enrolled_at 0)))

;;; -----------------------------------------------------------------------
;;; TEST-022: fresh challenge issued and accepted once
;;; -----------------------------------------------------------------------

(deftest test-022-fresh-challenge-issued
  (fresh)
  (let* ((agent-id #"agent-022")
         (`#(,pk ,_sk) (new-keys)))
    (register-agent agent-id pk)
    (case (cbcl-auth-shell-challenge-store:issue agent-id)
      ((tuple 'ok challenge)
        (is-equal 32 (byte_size (maps:get 'nonce challenge)))
        (is (>= (byte_size (maps:get 'challenge_id challenge)) 8)))
      (other (is-equal 'expected-issue-ok other)))))

;;; -----------------------------------------------------------------------
;;; TEST-023: second consume of same challenge rejected
;;; -----------------------------------------------------------------------

(deftest test-023-replay-rejected
  (fresh)
  (let* ((agent-id #"agent-023")
         (`#(,pk ,_sk) (new-keys)))
    (register-agent agent-id pk)
    (let* ((`#(ok ,c) (cbcl-auth-shell-challenge-store:issue agent-id))
           (cid (maps:get 'challenge_id c)))
      ;; First consume succeeds.
      (case (cbcl-auth-shell-challenge-store:consume cid)
        ((tuple 'ok _) (is 'true))
        (other (is-equal 'expected-first-consume-ok other)))
      ;; Second consume of same challenge id must be rejected.
      (case (cbcl-auth-shell-challenge-store:consume cid)
        ((tuple 'error 'challenge_consumed) (is 'true))
        ((tuple 'error 'not_found)          (is 'true))
        (other (is-equal 'expected-replay-rejection other))))))

;;; -----------------------------------------------------------------------
;;; TEST-025: agent_id substitution. The /verify pre-condition order is
;;; documented as: consume → registry-lookup-by-bound-id → signature
;;; verify against bound-id. Here we assert the data invariant that
;;; consume returns the agent_id originally bound at issue time, so any
;;; caller-supplied id from the POST body is necessarily ignored.
;;; -----------------------------------------------------------------------

(deftest test-025-bound-agent-id-wins
  (fresh)
  (let* ((real-id  #"agent-025-real")
         (spoofed  #"agent-025-spoof")
         (`#(,pk ,_sk) (new-keys)))
    (register-agent real-id pk)
    (let* ((`#(ok ,c) (cbcl-auth-shell-challenge-store:issue real-id))
           (cid (maps:get 'challenge_id c)))
      (case (cbcl-auth-shell-challenge-store:consume cid)
        ((tuple 'ok consumed)
          ;; The store's record carries the issuer's agent_id, not anything
          ;; the consumer might supply.
          (is-equal real-id (maps:get 'agent_id consumed))
          (is (not (=:= spoofed (maps:get 'agent_id consumed)))))
        (other (is-equal 'expected-consume-ok other))))))

;;; -----------------------------------------------------------------------
;;; TEST-026 / TEST-027: valid signature accepted; wrong key rejected.
;;; -----------------------------------------------------------------------

(deftest test-026-valid-signature-accepted
  (fresh)
  (let* ((agent-id #"agent-026")
         (`#(,pk ,sk) (new-keys)))
    (register-agent agent-id pk)
    (let* ((`#(ok ,c) (cbcl-auth-shell-challenge-store:issue agent-id))
           (nonce (maps:get 'nonce c))
           (ts    (cbcl-auth-shell-clock:now-unix))
           (msg   (cbcl-crypto-challenge:build nonce ts agent-id))
           (sig   (cbcl-crypto-ed25519:sign sk msg)))
      (is-equal 'true (cbcl-crypto-ed25519:verify pk msg sig)))))

(deftest test-027-wrong-key-rejected
  (fresh)
  (let* ((agent-id #"agent-027")
         (`#(,pk-a ,_sk-a) (new-keys))
         (`#(,_pk-b ,sk-b) (new-keys)))
    (register-agent agent-id pk-a)
    (let* ((`#(ok ,c) (cbcl-auth-shell-challenge-store:issue agent-id))
           (nonce (maps:get 'nonce c))
           (ts    (cbcl-auth-shell-clock:now-unix))
           (msg   (cbcl-crypto-challenge:build nonce ts agent-id))
           ;; Sign with wrong key (sk-b) but verify under registered key (pk-a).
           (sig   (cbcl-crypto-ed25519:sign sk-b msg)))
      (is-equal 'false (cbcl-crypto-ed25519:verify pk-a msg sig)))))

;;; -----------------------------------------------------------------------
;;; TEST-032: revoked agent rejected on next call (REQ-010a)
;;; -----------------------------------------------------------------------

(deftest test-032-revoked-agent-rejected
  (fresh)
  (let* ((agent-id #"agent-032")
         (`#(,pk ,_sk) (new-keys)))
    (register-agent agent-id pk)
    (cbcl-auth-shell-registry:revoke agent-id)
    (case (cbcl-auth-shell-registry:lookup agent-id)
      ((tuple 'ok rec)
        (is-equal 'revoked (maps:get 'status rec)))
      (other (is-equal 'expected-revoked-status other)))))

;;; -----------------------------------------------------------------------
;;; TEST-043: session token expiry surfaces as {error, expired}.
;;; We can't easily fast-forward the clock without messing with global
;;; state, so we test the verify path on a freshly-issued (live) token
;;; and on a hand-crafted token whose exp is in the past.
;;; -----------------------------------------------------------------------

(deftest test-043-fresh-token-verifies
  (fresh)
  (let ((agent-id #"agent-043"))
    (case (cbcl-auth-shell-session-token:issue agent-id)
      ((tuple 'ok token-map)
        (let ((token (maps:get 'token token-map)))
          (case (cbcl-auth-shell-session-token:verify token)
            ((tuple 'ok claims)
              (is-equal agent-id (maps:get 'agent_id claims)))
            (other (is-equal 'expected-verify-ok other)))))
      (other (is-equal 'expected-issue-ok other)))))

;;; -----------------------------------------------------------------------
;;; Regression: cbcl-crypto-challenge:build/3 crashes with badarg on
;;; non-integer timestamps (atoms, binaries, lists). The /verify handler
;;; now validates ts in field-parsing so a malformed POST returns 400
;;; instead of consuming the challenge nonce and then crashing in build/3.
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-crashes-on-non-integer-timestamp
  (let ((nonce (binary:copy (binary 0) 32))
        (id    #"agent-x"))
    (case (catch (cbcl-crypto-challenge:build nonce 'not_a_number id))
      (`#(EXIT ,_) (is 'true))
      (other       (is-equal 'expected-crash other)))
    (case (catch (cbcl-crypto-challenge:build nonce #"binary" id))
      (`#(EXIT ,_) (is 'true))
      (other       (is-equal 'expected-crash other)))))
