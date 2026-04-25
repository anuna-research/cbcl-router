;;;; Unit tests for cbcl-crypto-audit-mac (REQ-012).
;;;;
;;;; TEST-044: HMAC chain detects tampering.
;;;; Also verifies: first-entry zero-prefix convention, output length, determinism.

(defmodule cbcl-crypto-audit-mac-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun zero-mac ()
  ;; prev_entry_mac for the first audit entry (REQ-012)
  (binary:copy #"\x00" 32))

;;; -----------------------------------------------------------------------
;;; TEST-044: HMAC chain detects tampering
;;; -----------------------------------------------------------------------

(deftest test-044-hmac-chain-detects-tampering
  (let* ((k-audit (binary:copy #"\xAA" 32))
         ;; Build an honest five-entry chain
         (mac1 (cbcl-crypto-audit-mac:compute k-audit (zero-mac) #"entry-1"))
         (mac2 (cbcl-crypto-audit-mac:compute k-audit mac1 #"entry-2"))
         (mac3 (cbcl-crypto-audit-mac:compute k-audit mac2 #"entry-3"))
         (mac4 (cbcl-crypto-audit-mac:compute k-audit mac3 #"entry-4"))
         (_ (cbcl-crypto-audit-mac:compute k-audit mac4 #"entry-5"))
         ;; Tamper: silently rewrite entry-3
         (mac3-tampered (cbcl-crypto-audit-mac:compute k-audit mac2 #"entry-3-TAMPERED"))
         ;; Recompute entry-4 from the tampered chain
         (mac4-from-tamper (cbcl-crypto-audit-mac:compute k-audit mac3-tampered #"entry-4")))
    ;; The honest mac4 and the tampered mac4 must diverge
    (is (not (=:= mac4 mac4-from-tamper)))))

;;; -----------------------------------------------------------------------
;;; Basic properties
;;; -----------------------------------------------------------------------

(deftest test-audit-mac-output-length
  (let* ((k-audit (binary:copy #"\xBB" 32))
         (mac     (cbcl-crypto-audit-mac:compute k-audit (zero-mac) #"entry")))
    (is-equal 32 (byte_size mac))))

(deftest test-audit-mac-deterministic
  (let* ((k-audit (binary:copy #"\xCC" 32))
         (prev    (zero-mac))
         (bytes   #"entry-bytes"))
    (is-equal (cbcl-crypto-audit-mac:compute k-audit prev bytes)
              (cbcl-crypto-audit-mac:compute k-audit prev bytes))))

(deftest test-audit-mac-first-entry-uses-zero-prev
  ;; Two independent first-entries under the same key and content must be equal
  (let* ((k-audit (binary:copy #"\xDD" 32))
         (mac-a   (cbcl-crypto-audit-mac:compute k-audit (zero-mac) #"first-entry"))
         (mac-b   (cbcl-crypto-audit-mac:compute k-audit (zero-mac) #"first-entry")))
    (is-equal mac-a mac-b)))

(deftest test-audit-mac-varies-with-entry-bytes
  (let* ((k-audit (binary:copy #"\xEE" 32))
         (prev    (zero-mac))
         (mac-a   (cbcl-crypto-audit-mac:compute k-audit prev #"entry-A"))
         (mac-b   (cbcl-crypto-audit-mac:compute k-audit prev #"entry-B")))
    (is (not (=:= mac-a mac-b)))))
