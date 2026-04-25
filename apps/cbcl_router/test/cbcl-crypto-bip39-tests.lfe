;;;; Unit tests for cbcl-crypto-bip39 (REQ-002).
;;;;
;;;; Covers: encode/decode roundtrip, wordlist membership, boundary indices,
;;;;         unknown-word and wrong-arity decode errors.

(defmodule cbcl-crypto-bip39-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; ---------------------------------------------------------------------------
;;; encode: known boundary values
;;; ---------------------------------------------------------------------------

(deftest test-bip39-encode-all-zeros
  (is-equal '("abandon" "abandon" "abandon")
            (cbcl-crypto-bip39:encode (tuple 0 0 0))))

(deftest test-bip39-encode-all-max
  (is-equal '("zoo" "zoo" "zoo")
            (cbcl-crypto-bip39:encode (tuple 2047 2047 2047))))

(deftest test-bip39-encode-mixed-indices
  (let ((phrase (cbcl-crypto-bip39:encode (tuple 100 500 1000))))
    (is-equal 3 (length phrase))))

;;; ---------------------------------------------------------------------------
;;; decode: known boundary values (TEST-003 roundtrip)
;;; ---------------------------------------------------------------------------

(deftest test-bip39-decode-all-zeros
  (is-equal (tuple 'ok (tuple 0 0 0))
            (cbcl-crypto-bip39:decode '("abandon" "abandon" "abandon"))))

(deftest test-bip39-decode-all-max
  (is-equal (tuple 'ok (tuple 2047 2047 2047))
            (cbcl-crypto-bip39:decode '("zoo" "zoo" "zoo"))))

;;; ---------------------------------------------------------------------------
;;; Roundtrip: encode → decode is identity (TEST-003)
;;; ---------------------------------------------------------------------------

(deftest test-bip39-roundtrip-zeros
  (let* ((indices (tuple 0 0 0))
         (phrase  (cbcl-crypto-bip39:encode indices)))
    (is-equal (tuple 'ok indices)
              (cbcl-crypto-bip39:decode phrase))))

(deftest test-bip39-roundtrip-max
  (let* ((indices (tuple 2047 2047 2047))
         (phrase  (cbcl-crypto-bip39:encode indices)))
    (is-equal (tuple 'ok indices)
              (cbcl-crypto-bip39:decode phrase))))

(deftest test-bip39-roundtrip-mixed
  (let* ((indices (tuple 100 500 1000))
         (phrase  (cbcl-crypto-bip39:encode indices)))
    (is-equal (tuple 'ok indices)
              (cbcl-crypto-bip39:decode phrase))))

(deftest test-bip39-roundtrip-boundaries
  (let* ((indices (tuple 0 1023 2047))
         (phrase  (cbcl-crypto-bip39:encode indices)))
    (is-equal (tuple 'ok indices)
              (cbcl-crypto-bip39:decode phrase))))

;;; ---------------------------------------------------------------------------
;;; Membership: every encoded word is a valid BIP39 word (TEST-004)
;;; ---------------------------------------------------------------------------

(deftest test-bip39-all-encoded-words-in-wordlist
  (let ((phrase (cbcl-crypto-bip39:encode (tuple 42 512 1999))))
    (is (lists:all (lambda (w) (cbcl-crypto-bip39:valid-word? w)) phrase))))

(deftest test-bip39-valid-word-known
  (is (cbcl-crypto-bip39:valid-word? "abandon")))

(deftest test-bip39-valid-word-last
  (is (cbcl-crypto-bip39:valid-word? "zoo")))

(deftest test-bip39-valid-word-unknown
  (is (not (cbcl-crypto-bip39:valid-word? "notaword"))))

(deftest test-bip39-valid-word-empty
  (is (not (cbcl-crypto-bip39:valid-word? ""))))

;;; ---------------------------------------------------------------------------
;;; Error cases: out-of-range index
;;; ---------------------------------------------------------------------------

(deftest test-bip39-encode-negative-index-raises
  (is-equal 'bad_index
            (try
              (cbcl-crypto-bip39:encode (tuple -1 0 0))
              (catch
                ((tuple 'error reason _) reason)))))

(deftest test-bip39-encode-too-large-index-raises
  (is-equal 'bad_index
            (try
              (cbcl-crypto-bip39:encode (tuple 0 2048 0))
              (catch
                ((tuple 'error reason _) reason)))))

(deftest test-bip39-encode-non-tuple-raises
  (is-equal 'bad_index
            (try
              (cbcl-crypto-bip39:encode '(0 0 0))
              (catch
                ((tuple 'error reason _) reason)))))

;;; ---------------------------------------------------------------------------
;;; Error cases: decode unknown words / wrong arity
;;; ---------------------------------------------------------------------------

(deftest test-bip39-decode-unknown-word
  (is-equal (tuple 'error 'unknown_word)
            (cbcl-crypto-bip39:decode '("notaword" "abandon" "zoo"))))

(deftest test-bip39-decode-wrong-length-short
  (is-equal (tuple 'error 'invalid_phrase)
            (cbcl-crypto-bip39:decode '("abandon" "zoo"))))

(deftest test-bip39-decode-wrong-length-long
  (is-equal (tuple 'error 'invalid_phrase)
            (cbcl-crypto-bip39:decode '("abandon" "zoo" "ability" "able"))))

(deftest test-bip39-decode-empty-phrase
  (is-equal (tuple 'error 'invalid_phrase)
            (cbcl-crypto-bip39:decode '())))
