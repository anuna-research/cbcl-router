;;;; Unit tests for cbcl-crypto-subkeys (REQ-014).
;;;;
;;;; Verifies: output length, determinism, domain separation.

(defmodule cbcl-crypto-subkeys-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(deftest test-subkeys-output-length
  (let* ((secret  (binary:copy #"\xCC" 32))
         (k-mnem  (cbcl-crypto-subkeys:derive-mnemonic-key secret))
         (k-audit (cbcl-crypto-subkeys:derive-audit-key secret)))
    (is-equal 32 (byte_size k-mnem))
    (is-equal 32 (byte_size k-audit))))

(deftest test-subkeys-deterministic
  (let* ((secret (binary:copy #"\xDD" 32)))
    (is-equal (cbcl-crypto-subkeys:derive-mnemonic-key secret)
              (cbcl-crypto-subkeys:derive-mnemonic-key secret))
    (is-equal (cbcl-crypto-subkeys:derive-audit-key secret)
              (cbcl-crypto-subkeys:derive-audit-key secret))))

(deftest test-subkeys-domain-separation
  ;; k_mnemonic and k_audit must be distinct even for the same server_secret
  (let* ((secret  (binary:copy #"\xEE" 32))
         (k-mnem  (cbcl-crypto-subkeys:derive-mnemonic-key secret))
         (k-audit (cbcl-crypto-subkeys:derive-audit-key secret)))
    (is (not (=:= k-mnem k-audit)))))

(deftest test-subkeys-differ-across-secrets
  (let* ((s1 (binary:copy #"\x01" 32))
         (s2 (binary:copy #"\x02" 32)))
    (is (not (=:= (cbcl-crypto-subkeys:derive-mnemonic-key s1)
                  (cbcl-crypto-subkeys:derive-mnemonic-key s2))))
    (is (not (=:= (cbcl-crypto-subkeys:derive-audit-key s1)
                  (cbcl-crypto-subkeys:derive-audit-key s2))))))
