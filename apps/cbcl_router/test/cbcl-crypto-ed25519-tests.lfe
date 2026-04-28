;;;; Unit tests for cbcl-crypto-ed25519 (CON-001; REQ-001, REQ-009).
;;;;
;;;; Verifies: keygen determinism, key sizes, sign/verify roundtrip,
;;;;   wrong-sig/key/message rejection, malformed-input safety (no throws).

(defmodule cbcl-crypto-ed25519-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun test-seed-a () (binary:copy (binary 1) 32))
(defun test-seed-b () (binary:copy (binary 2) 32))
(defun test-message () #"cbcl-auth-challenge-payload")

;;; -----------------------------------------------------------------------
;;; keygen: deterministic — same seed produces same key pair
;;; -----------------------------------------------------------------------

(deftest test-ed25519-keygen-deterministic
  (let ((`#(,pk1 ,sk1) (cbcl-crypto-ed25519:keygen (test-seed-a)))
        (`#(,pk2 ,sk2) (cbcl-crypto-ed25519:keygen (test-seed-a))))
    (is-equal pk1 pk2)
    (is-equal sk1 sk2)))

;;; -----------------------------------------------------------------------
;;; keygen: public key is 32 bytes
;;; -----------------------------------------------------------------------

(deftest test-ed25519-keygen-pubkey-size
  (let ((`#(,pk ,_sk) (cbcl-crypto-ed25519:keygen (test-seed-a))))
    (is-equal 32 (byte_size pk))))

;;; -----------------------------------------------------------------------
;;; keygen: private (signing) key is 64 bytes
;;; -----------------------------------------------------------------------

(deftest test-ed25519-keygen-privkey-size
  (let ((`#(,_pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a))))
    (is-equal 64 (byte_size sk))))

;;; -----------------------------------------------------------------------
;;; keygen: different seeds produce different key pairs
;;; -----------------------------------------------------------------------

(deftest test-ed25519-keys-differ-across-seeds
  (let ((`#(,pk-a ,_) (cbcl-crypto-ed25519:keygen (test-seed-a)))
        (`#(,pk-b ,_) (cbcl-crypto-ed25519:keygen (test-seed-b))))
    (is (not (=:= pk-a pk-b)))))

;;; -----------------------------------------------------------------------
;;; sign: detached signature is 64 bytes
;;; -----------------------------------------------------------------------

(deftest test-ed25519-sign-returns-64-bytes
  (let* ((`#(,_pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (sig (cbcl-crypto-ed25519:sign sk (test-message))))
    (is-equal 64 (byte_size sig))))

;;; -----------------------------------------------------------------------
;;; sign: deterministic — same key and message produce same signature
;;; -----------------------------------------------------------------------

(deftest test-ed25519-sign-deterministic
  (let* ((`#(,_pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (msg (test-message)))
    (is-equal (cbcl-crypto-ed25519:sign sk msg)
              (cbcl-crypto-ed25519:sign sk msg))))

;;; -----------------------------------------------------------------------
;;; verify: valid signature returns true
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-roundtrip
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (sig (cbcl-crypto-ed25519:sign sk (test-message))))
    (is (cbcl-crypto-ed25519:verify pk (test-message) sig))))

;;; -----------------------------------------------------------------------
;;; verify: bit-flipped signature returns false
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-wrong-sig-returns-false
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (sig         (cbcl-crypto-ed25519:sign sk (test-message)))
         (first-byte  (binary:at sig 0))
         (rest        (binary:part sig 1 (- (byte_size sig) 1)))
         (flipped     (bxor first-byte 255))
         (bad-sig     (binary flipped (rest binary))))
    (is (not (cbcl-crypto-ed25519:verify pk (test-message) bad-sig)))))

;;; -----------------------------------------------------------------------
;;; verify: wrong public key returns false
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-wrong-key-returns-false
  (let* ((`#(,pk-a ,sk-a) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (`#(,pk-b ,_)    (cbcl-crypto-ed25519:keygen (test-seed-b)))
         (sig              (cbcl-crypto-ed25519:sign sk-a (test-message))))
    (is (not (cbcl-crypto-ed25519:verify pk-b (test-message) sig)))))

;;; -----------------------------------------------------------------------
;;; verify: different message returns false
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-wrong-message-returns-false
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (sig          (cbcl-crypto-ed25519:sign sk (test-message))))
    (is (not (cbcl-crypto-ed25519:verify pk #"tampered-message" sig)))))

;;; -----------------------------------------------------------------------
;;; verify: malformed (short) signature returns false — never throws
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-malformed-sig-returns-false
  (let* ((`#(,pk ,_sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (bad-sig       #"tooshort"))
    (is (not (cbcl-crypto-ed25519:verify pk (test-message) bad-sig)))))

;;; -----------------------------------------------------------------------
;;; verify: malformed (short) public key returns false — never throws
;;; -----------------------------------------------------------------------

(deftest test-ed25519-verify-malformed-pubkey-returns-false
  (let* ((`#(,_pk ,sk) (cbcl-crypto-ed25519:keygen (test-seed-a)))
         (sig           (cbcl-crypto-ed25519:sign sk (test-message)))
         (bad-pk        #"shortkey"))
    (is (not (cbcl-crypto-ed25519:verify bad-pk (test-message) sig)))))
