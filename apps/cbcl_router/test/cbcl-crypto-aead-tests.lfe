;;;; Unit tests for cbcl-crypto-aead (TEST-014; REQ-006).
;;;;
;;;; TEST-014: tampered ciphertext returns {error, payload_tampered}
;;;; Also verifies: roundtrip, determinism, ciphertext growth, AAD binding,
;;;;   wrong-key and wrong-nonce rejection.

(defmodule cbcl-crypto-aead-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun test-key   () (binary:copy (binary 1) 32))
(defun test-nonce () (binary:copy (binary 2) 12))
(defun test-aad   () #"cbcl-enrollment-payload-v1")

;;; -----------------------------------------------------------------------
;;; TEST-014: tampered ciphertext detected
;;; -----------------------------------------------------------------------

(deftest test-014-tampered-ciphertext-returns-payload-tampered
  (let* ((key        (test-key))
         (nonce      (test-nonce))
         (aad        (test-aad))
         (plaintext  #"enrollment-payload-bytes")
         (ciphertext (cbcl-crypto-aead:encrypt key nonce aad plaintext))
         ;; Flip the first byte of the ciphertext
         (first-byte (binary:at ciphertext 0))
         (rest       (binary:part ciphertext 1 (- (byte_size ciphertext) 1)))
         (flipped    (bxor first-byte 255))
         (tampered   (binary flipped (rest binary)))
         (result     (cbcl-crypto-aead:decrypt key nonce aad tampered)))
    (is-equal #(error payload_tampered) result)))

;;; -----------------------------------------------------------------------
;;; Round-trip: encrypt then decrypt recovers the original plaintext
;;; -----------------------------------------------------------------------

(deftest test-aead-roundtrip
  (let* ((key        (test-key))
         (nonce      (test-nonce))
         (aad        (test-aad))
         (plaintext  #"hello enrollment world")
         (ciphertext (cbcl-crypto-aead:encrypt key nonce aad plaintext))
         (result     (cbcl-crypto-aead:decrypt key nonce aad ciphertext)))
    (is-equal `#(ok ,plaintext) result)))

;;; -----------------------------------------------------------------------
;;; Determinism: same inputs produce the same ciphertext
;;; -----------------------------------------------------------------------

(deftest test-aead-deterministic
  (let* ((key   (test-key))
         (nonce (test-nonce))
         (aad   (test-aad))
         (pt    #"determinism-check"))
    (is-equal (cbcl-crypto-aead:encrypt key nonce aad pt)
              (cbcl-crypto-aead:encrypt key nonce aad pt))))

;;; -----------------------------------------------------------------------
;;; Ciphertext is 16 bytes longer (Poly1305 tag)
;;; -----------------------------------------------------------------------

(deftest test-aead-ciphertext-grows-by-tag
  (let* ((key   (test-key))
         (nonce (test-nonce))
         (aad   (test-aad))
         (pt    #"tag-size-check")
         (ct    (cbcl-crypto-aead:encrypt key nonce aad pt)))
    (is-equal (+ (byte_size pt) 16) (byte_size ct))))

;;; -----------------------------------------------------------------------
;;; AAD binding: wrong AAD causes decryption failure
;;; -----------------------------------------------------------------------

(deftest test-aead-wrong-aad-rejected
  (let* ((key        (test-key))
         (nonce      (test-nonce))
         (ciphertext (cbcl-crypto-aead:encrypt key nonce (test-aad) #"payload"))
         (result     (cbcl-crypto-aead:decrypt key nonce #"wrong-aad" ciphertext)))
    (is-equal #(error payload_tampered) result)))

;;; -----------------------------------------------------------------------
;;; Wrong key causes decryption failure
;;; -----------------------------------------------------------------------

(deftest test-aead-wrong-key-rejected
  (let* ((key        (test-key))
         (wrong-key  (binary:copy (binary 255) 32))
         (nonce      (test-nonce))
         (aad        (test-aad))
         (ciphertext (cbcl-crypto-aead:encrypt key nonce aad #"payload"))
         (result     (cbcl-crypto-aead:decrypt wrong-key nonce aad ciphertext)))
    (is-equal #(error payload_tampered) result)))

;;; -----------------------------------------------------------------------
;;; Wrong nonce causes decryption failure
;;; -----------------------------------------------------------------------

(deftest test-aead-wrong-nonce-rejected
  (let* ((key         (test-key))
         (nonce       (test-nonce))
         (wrong-nonce (binary:copy (binary 255) 12))
         (aad         (test-aad))
         (ciphertext  (cbcl-crypto-aead:encrypt key nonce aad #"payload"))
         (result      (cbcl-crypto-aead:decrypt key wrong-nonce aad ciphertext)))
    (is-equal #(error payload_tampered) result)))

;;; -----------------------------------------------------------------------
;;; Ciphertext differs from plaintext
;;; -----------------------------------------------------------------------

(deftest test-aead-ciphertext-not-plaintext
  (let* ((key       (test-key))
         (nonce     (test-nonce))
         (aad       (test-aad))
         (plaintext #"must-not-appear-verbatim")
         (ct        (cbcl-crypto-aead:encrypt key nonce aad plaintext)))
    (is (not (=:= plaintext ct)))))
