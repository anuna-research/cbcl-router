;;;; Unit tests for cbcl-crypto-challenge (REQ-008, REQ-009).
;;;;
;;;; Verifies: canonical byte layout for auth challenge (build/3) and
;;;; enrollment proof-of-possession (build-enrollment-pop/2), plus
;;;; sign/verify integration with cbcl-crypto-ed25519.

(defmodule cbcl-crypto-challenge-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun test-nonce ()      (binary:copy (binary 1) 32))
(defun test-ts ()         1704067200)    ;; 2024-01-01 00:00:00 UTC
(defun test-agent-id ()   #"agent-4")
(defun test-seed ()       (binary:copy (binary 2) 32))
(defun test-session-key () (binary:copy (binary 4) 32))

;;; -----------------------------------------------------------------------
;;; build/3: total length = 32 (nonce) + 8 (timestamp) + len(agent_id)
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-total-length
  (let ((msg (cbcl-crypto-challenge:build (test-nonce) (test-ts) (test-agent-id))))
    (is-equal 47 (byte_size msg))))

;;; -----------------------------------------------------------------------
;;; build/3: first 32 bytes are the nonce verbatim
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-nonce-prefix
  (let* ((msg    (cbcl-crypto-challenge:build (test-nonce) (test-ts) (test-agent-id)))
         (prefix (binary:part msg 0 32)))
    (is-equal (test-nonce) prefix)))

;;; -----------------------------------------------------------------------
;;; build/3: bytes 32-39 encode the timestamp as 8-byte big-endian uint64
;;;          1704067200 = 0x0000000065920080
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-timestamp-big-endian
  (let* ((msg     (cbcl-crypto-challenge:build (test-nonce) (test-ts) (test-agent-id)))
         (ts-part (binary:part msg 32 8)))
    (is-equal (binary 0 0 0 0 101 146 0 128) ts-part)))

;;; -----------------------------------------------------------------------
;;; build/3: trailing bytes are the agent_id UTF-8 bytes
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-agent-id-suffix
  (let* ((msg    (cbcl-crypto-challenge:build (test-nonce) (test-ts) (test-agent-id)))
         (suffix (binary:part msg 40 7)))
    (is-equal (test-agent-id) suffix)))

;;; -----------------------------------------------------------------------
;;; build/3: different inputs produce different messages
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-different-nonces-differ
  (let* ((msg-a (cbcl-crypto-challenge:build (binary:copy (binary 1) 32) (test-ts) (test-agent-id)))
         (msg-b (cbcl-crypto-challenge:build (binary:copy (binary 2) 32) (test-ts) (test-agent-id))))
    (is (not (=:= msg-a msg-b)))))

(deftest test-challenge-build-different-timestamps-differ
  (let* ((msg-a (cbcl-crypto-challenge:build (test-nonce) 1704067200 (test-agent-id)))
         (msg-b (cbcl-crypto-challenge:build (test-nonce) 1704067261 (test-agent-id))))
    (is (not (=:= msg-a msg-b)))))

(deftest test-challenge-build-different-agents-differ
  (let* ((msg-a (cbcl-crypto-challenge:build (test-nonce) (test-ts) #"agent-4"))
         (msg-b (cbcl-crypto-challenge:build (test-nonce) (test-ts) #"agent-5")))
    (is (not (=:= msg-a msg-b)))))

;;; -----------------------------------------------------------------------
;;; build/3: signs and verifies correctly with Ed25519
;;; -----------------------------------------------------------------------

(deftest test-challenge-build-sign-verify-roundtrip
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed)))
         (msg (cbcl-crypto-challenge:build (test-nonce) (test-ts) (test-agent-id)))
         (sig (cbcl-crypto-ed25519:sign sk msg)))
    (is (cbcl-crypto-ed25519:verify pk msg sig))))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: length = 19 (prefix) + len(agent_id) + 32 (sha256)
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-total-length
  (let ((msg (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (test-session-key))))
    (is-equal 58 (byte_size msg))))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: first 19 bytes are "cbcl-enrollment-pop"
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-starts-with-prefix
  (let* ((msg    (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (test-session-key)))
         (prefix (binary:part msg 0 19)))
    (is-equal #"cbcl-enrollment-pop" prefix)))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: agent_id bytes follow the prefix
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-agent-id-follows-prefix
  (let* ((agent-id (test-agent-id))
         (msg      (cbcl-crypto-challenge:build-enrollment-pop agent-id (test-session-key)))
         (ai-part  (binary:part msg 19 (byte_size agent-id))))
    (is-equal agent-id ai-part)))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: final 32 bytes are SHA256(session_key)
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-ends-with-sha256
  (let* ((k-hash    (crypto:hash 'sha256 (test-session-key)))
         (msg       (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (test-session-key)))
         (hash-part (binary:part msg (+ 19 (byte_size (test-agent-id))) 32)))
    (is-equal k-hash hash-part)))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: different inputs produce different messages
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-different-agents-differ
  (let* ((msg-a (cbcl-crypto-challenge:build-enrollment-pop #"agent-A" (test-session-key)))
         (msg-b (cbcl-crypto-challenge:build-enrollment-pop #"agent-B" (test-session-key))))
    (is (not (=:= msg-a msg-b)))))

(deftest test-enrollment-pop-different-keys-differ
  (let* ((msg-a (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (binary:copy (binary 4) 32)))
         (msg-b (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (binary:copy (binary 5) 32))))
    (is (not (=:= msg-a msg-b)))))

;;; -----------------------------------------------------------------------
;;; build-enrollment-pop/2: signs and verifies correctly with Ed25519
;;; -----------------------------------------------------------------------

(deftest test-enrollment-pop-sign-verify-roundtrip
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed)))
         (msg (cbcl-crypto-challenge:build-enrollment-pop (test-agent-id) (test-session-key)))
         (sig (cbcl-crypto-ed25519:sign sk msg)))
    (is (cbcl-crypto-ed25519:verify pk msg sig))))
