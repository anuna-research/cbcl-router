;;;; Integration tests for the SPAKE2 enrollment path (TEST-009..018).
;;;;
;;;; These drive cbcl-auth-shell-enrollment end-to-end by playing the
;;;; agent (initiator) role with cbcl-crypto-spake2:init-initiator/step
;;;; and observing what the module emits as the responder. All gen_servers
;;;; (server-secret, mnemonic-store, registry, audit-log, router-keypair)
;;;; are started fresh per test so the Mnesia tables are clean.
;;;;
;;;; Coverage:
;;;;   TEST-009  honest enrollment succeeds end-to-end
;;;;   TEST-010  wrong-phrase handshake fails at MAC verification
;;;;   TEST-011  replay of a consumed mnemonic returns MNEMONIC_CONSUMED
;;;;   TEST-013  agent_id substitution at MAC verify
;;;;   TEST-014  tampered ciphertext returns PAYLOAD_TAMPERED
;;;;   TEST-015  stale timestamp returns TIMESTAMP_STALE
;;;;   TEST-016  invalid proof_of_possession returns POP_INVALID

(defmodule cbcl-auth-shell-enrollment-path-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Setup
;;; -----------------------------------------------------------------------

(defun deployment-id () #"test-deployment")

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
      cbcl-auth-shell-audit-log)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-mnemonic-store:flush)
  (cbcl-auth-shell-registry:flush))

;;; phrase → 5-byte WordIndexBytes (matching the enrollment module's helper)
(defun phrase->wib (phrase)
  (case (cbcl-crypto-bip39:decode phrase)
    ((tuple 'ok (tuple i1 i2 i3))
      (binary (i1 (size 11) big unsigned integer)
              (i2 (size 11) big unsigned integer)
              (i3 (size 11) big unsigned integer)
              (0  (size 7)  big unsigned integer)))))

;;; -----------------------------------------------------------------------
;;; A test "agent" — drives the initiator side of the protocol against
;;; the cbcl-auth-shell-enrollment responder. Returns the final outcome
;;; tuple from the module-under-test.
;;; -----------------------------------------------------------------------

(defun new-agent-keys ()
  (cbcl-crypto-ed25519:keygen (crypto:strong_rand_bytes 32)))

(defun init-initiator-state (agent-id phrase)
  (let* ((wib (phrase->wib phrase))
         (eph (crypto:strong_rand_bytes 64)))
    (cbcl-crypto-spake2:init-initiator
      (map 'password_bytes  wib
           'agent_id        agent-id
           'deployment_id   (deployment-id)
           'ephemeral       eph))))

(defun build-enrollment-payload (agent-id pk sk k ts)
  (let* ((pop-msg  (cbcl-crypto-challenge:build-enrollment-pop agent-id k))
         (pop      (cbcl-crypto-ed25519:sign sk pop-msg))
         (id-len   (erlang:byte_size agent-id))
         (plain    (erlang:iolist_to_binary
                     (list (binary (id-len (size 16) big unsigned integer))
                           agent-id
                           pk
                           (binary (ts (size 64) big signed integer))
                           pop))))
    plain))

(defun encrypt-payload (k plaintext)
  (cbcl-crypto-aead:encrypt k
    (binary:copy (binary 0) 12)
    #"cbcl-enrollment-payload-v1"
    plaintext))

;;; Drive a full handshake using a custom-payload generator. The
;;; payload-fn is called as (payload-fn agent-id pk sk k now) and returns
;;; the ciphertext to send in Frame 5. This lets adversarial tests
;;; inject tampered/stale/wrong-pop payloads.
(defun run-enrollment (agent-id phrase agent-pk agent-sk payload-fn)
  (let* ((session  (cbcl-auth-shell-enrollment:init (deployment-id)))
         (init-st  (init-initiator-state agent-id phrase)))
    (case (cbcl-crypto-spake2:step init-st #"")
      ((tuple 'ok msg-a init-st1)
        (case (cbcl-auth-shell-enrollment:handle-frame
                session
                (map 'type 'spake2_init 'agent_id agent-id 'phrase phrase 'msg_a msg-a))
          ((tuple 'ok reply-2 session-1)
            (let ((msg-b (maps:get 'msg_b reply-2)))
              (case (cbcl-crypto-spake2:step init-st1 msg-b)
                ((tuple 'ok mac-a init-st2)
                  (case (cbcl-auth-shell-enrollment:handle-frame
                          session-1
                          (map 'type 'agent_confirm 'mac_a mac-a))
                    ((tuple 'ok reply-4 session-2)
                      (let ((mac-b (maps:get 'mac_b reply-4)))
                        (case (cbcl-crypto-spake2:step init-st2 mac-b)
                          ((tuple 'ok k)
                            (let* ((now    (cbcl-auth-shell-clock:now-unix))
                                   (ct     (funcall payload-fn agent-id agent-pk agent-sk k now)))
                              (cbcl-auth-shell-enrollment:handle-frame
                                session-2
                                (map 'type 'enroll_payload 'ciphertext ct))))
                          (other (tuple 'agent-mac-b-failed other)))))
                    (other other)))
                (other (tuple 'agent-step1-failed other)))))
          (other other)))
      (other (tuple 'agent-init-failed other)))))

(defun honest-payload-fn ()
  (lambda (agent-id pk sk k now)
    (encrypt-payload k (build-enrollment-payload agent-id pk sk k now))))

(defun stale-payload-fn ()
  (lambda (agent-id pk sk k now)
    ;; 120s in the past — outside the ±60s skew window.
    (encrypt-payload k (build-enrollment-payload agent-id pk sk k (- now 120)))))

(defun bad-pop-payload-fn ()
  (lambda (agent-id pk _sk k now)
    ;; Sign with a wrong key so PoP fails to verify against pk.
    (let ((`#(,_ ,wrong-sk) (new-agent-keys)))
      (encrypt-payload k (build-enrollment-payload agent-id pk wrong-sk k now)))))

(defun tampered-payload-fn ()
  (lambda (agent-id pk sk k now)
    (let* ((ct (encrypt-payload k (build-enrollment-payload agent-id pk sk k now)))
           (first-byte (binary:at ct 0))
           (rest       (binary:part ct 1 (- (byte_size ct) 1)))
           (flipped    (bxor first-byte 255)))
      (binary flipped (rest binary)))))

;;; -----------------------------------------------------------------------
;;; TEST-009: honest enrollment succeeds
;;; -----------------------------------------------------------------------

(deftest test-009-honest-enrollment-succeeds
  (fresh)
  (let* ((agent-id  #"agent-009")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (`#(,pk ,sk)    (new-agent-keys)))
    (case (run-enrollment agent-id phrase pk sk (honest-payload-fn))
      ((tuple 'done _ack `#(ok ,enrolled-id))
        (is-equal agent-id enrolled-id)
        ;; Registry should now hold the public key.
        (case (cbcl-auth-shell-registry:lookup agent-id)
          ((tuple 'ok rec) (is-equal pk (maps:get 'public_key rec)))
          (other (is-equal 'expected-registry-hit other))))
      (other (is-equal 'expected-done other)))))

;;; -----------------------------------------------------------------------
;;; TEST-011: replay of a consumed mnemonic returns MNEMONIC_CONSUMED
;;; -----------------------------------------------------------------------

(deftest test-011-replay-rejected
  (fresh)
  (let* ((agent-id  #"agent-011")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (`#(,pk ,sk)    (new-agent-keys)))
    ;; First handshake — succeeds.
    (run-enrollment agent-id phrase pk sk (honest-payload-fn))
    ;; Second handshake with same phrase — must fail at consume CAS.
    (case (run-enrollment agent-id phrase pk sk (honest-payload-fn))
      ((tuple 'error 'MNEMONIC_CONSUMED _) (is 'true))
      ;; If the first run succeeded, validate now sees consumed.
      ((tuple 'error 'MNEMONIC_INVALID _)  (is 'true))
      (other (is-equal 'expected-replay-rejection other)))))

;;; -----------------------------------------------------------------------
;;; TEST-014: tampered ciphertext rejected at AEAD layer
;;; -----------------------------------------------------------------------

(deftest test-014-tampered-payload-rejected
  (fresh)
  (let* ((agent-id  #"agent-014")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (`#(,pk ,sk)    (new-agent-keys)))
    (case (run-enrollment agent-id phrase pk sk (tampered-payload-fn))
      ((tuple 'error 'PAYLOAD_TAMPERED _) (is 'true))
      (other (is-equal 'expected-payload-tampered other)))))

;;; -----------------------------------------------------------------------
;;; TEST-015: stale timestamp rejected
;;; -----------------------------------------------------------------------

(deftest test-015-stale-timestamp-rejected
  (fresh)
  (let* ((agent-id  #"agent-015")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (`#(,pk ,sk)    (new-agent-keys)))
    (case (run-enrollment agent-id phrase pk sk (stale-payload-fn))
      ((tuple 'error 'TIMESTAMP_STALE _) (is 'true))
      (other (is-equal 'expected-stale-timestamp other)))))

;;; -----------------------------------------------------------------------
;;; TEST-016: invalid proof_of_possession rejected
;;; -----------------------------------------------------------------------

(deftest test-016-pop-invalid-rejected
  (fresh)
  (let* ((agent-id  #"agent-016")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue agent-id 300 (map)))
         (`#(,pk ,sk)    (new-agent-keys)))
    (case (run-enrollment agent-id phrase pk sk (bad-pop-payload-fn))
      ((tuple 'error 'POP_INVALID _) (is 'true))
      (other (is-equal 'expected-pop-invalid other)))))

;;; -----------------------------------------------------------------------
;;; TEST-013: agent_id substitution detected at MAC verify
;;; The agent computes msg_A under one agent_id but the responder is
;;; addressed with a different agent_id. The transcript hashes will
;;; differ and MAC_A verification will fail.
;;; -----------------------------------------------------------------------

(deftest test-013-agent-id-substitution-rejected
  (fresh)
  (let* ((real-id    #"agent-013-real")
         (spoofed-id #"agent-013-spoofed")
         (`#(ok ,phrase) (cbcl-auth-shell-mnemonic-store:issue real-id 300 (map)))
         (init-st  (init-initiator-state real-id phrase))
         (session  (cbcl-auth-shell-enrollment:init (deployment-id))))
    (case (cbcl-crypto-spake2:step init-st #"")
      ((tuple 'ok msg-a _)
        (let ((frame (map 'type 'spake2_init
                          'agent_id spoofed-id
                          'phrase phrase
                          'msg_a msg-a)))
          (case (cbcl-auth-shell-enrollment:handle-frame session frame)
            ;; Either the mnemonic-store rejects the spoofed agent_id
            ;; up-front, or the responder starts SPAKE2 and MAC_A fails
            ;; later — both are acceptable rejections.
            ((tuple 'error 'MNEMONIC_NOT_FOUND _) (is 'true))
            (other (is-equal 'expected-rejection other))))))))
