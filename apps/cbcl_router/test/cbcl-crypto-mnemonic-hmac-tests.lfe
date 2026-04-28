;;;; Unit tests for cbcl-crypto-mnemonic-hmac.
;;;;
;;;; Verifies: output length, determinism, sensitivity to entropy changes.

(defmodule cbcl-crypto-mnemonic-hmac-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(deftest test-mnemonic-hmac-output-length
  (let* ((k-mnem  (binary:copy #"\xAA" 32))
         (entropy #"test-enrollment-entropy"))
    (is-equal 32 (byte_size (cbcl-crypto-mnemonic-hmac:compute k-mnem entropy)))))

(deftest test-mnemonic-hmac-deterministic
  (let* ((k-mnem  (binary:copy #"\xBB" 32))
         (entropy #"test-enrollment-entropy"))
    (is-equal (cbcl-crypto-mnemonic-hmac:compute k-mnem entropy)
              (cbcl-crypto-mnemonic-hmac:compute k-mnem entropy))))

(deftest test-mnemonic-hmac-varies-with-entropy
  (let* ((k-mnem (binary:copy #"\xCC" 32))
         (h1     (cbcl-crypto-mnemonic-hmac:compute k-mnem #"entropy-A"))
         (h2     (cbcl-crypto-mnemonic-hmac:compute k-mnem #"entropy-B")))
    (is (not (=:= h1 h2)))))

(deftest test-mnemonic-hmac-varies-with-key
  (let* ((k1 (binary:copy #"\x11" 32))
         (k2 (binary:copy #"\x22" 32))
         (entropy #"same-entropy"))
    (is (not (=:= (cbcl-crypto-mnemonic-hmac:compute k1 entropy)
                  (cbcl-crypto-mnemonic-hmac:compute k2 entropy))))))
