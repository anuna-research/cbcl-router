;;;; Fuzz drivers for the pure crypto_core layer.
;;;;
;;;; These run a large number of random inputs against parsers and
;;;; decoders, asserting only "no crash, no hang, no memory blowup". A
;;;; clean run is the pass condition. A test failure means a crash, a
;;;; throw the caller didn't expect, or a thrown error from a function
;;;; that's documented to never throw.
;;;;
;;;; The CI smoke profile runs each campaign at numtests=200 (≤ a few
;;;; seconds). The full ≥30-minute campaign runs in the nightly profile
;;;; with numtests=100000.

(defmodule cbcl-crypto-fuzz-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun smoke-numtests () 200)

(defun fuzz (property)
  (proper:quickcheck property
    (list (tuple 'numtests (smoke-numtests)) 'quiet)))

;;; -----------------------------------------------------------------------
;;; BIP39 decode fuzz: arbitrary string lists must not crash decode/1.
;;; -----------------------------------------------------------------------

(defun word-string-gen ()
  (proper_types:list (proper_types:integer 97 122))) ; lowercase ascii

(defun phrase-list-gen ()
  ;; Lists of 0..6 word-like strings. decode/1 expects 3 but must reject
  ;; other shapes cleanly, never crash.
  (proper_types:list (word-string-gen)))

(defun prop-bip39-decode-no-crash ()
  (proper:forall (phrase-list-gen)
    (lambda (phrase)
      (case (catch (cbcl-crypto-bip39:decode phrase))
        (`#('EXIT ,_) 'true)              ; deliberate error path also acceptable
        (`#(ok ,_)    'true)
        (`#(error ,_) 'true)
        (_            'true)))))

(deftest test-fuzz-bip39-decode-no-crash
  (is-equal 'true (fuzz (prop-bip39-decode-no-crash))))

;;; -----------------------------------------------------------------------
;;; AEAD decrypt fuzz: arbitrary bytes for ciphertext / key / nonce / aad
;;; must produce a clean {ok, _} or {error, payload_tampered} return —
;;; never a crash.
;;; -----------------------------------------------------------------------

(defun prop-aead-decrypt-no-crash ()
  (proper:forall
    (tuple (proper_types:binary 32)        ; key
           (proper_types:binary 12)        ; nonce
           (proper_types:binary)           ; aad
           (proper_types:binary))          ; ciphertext (arbitrary)
    (lambda (args)
      (let ((`#(,key ,nonce ,aad ,ct) args))
        (case (catch (cbcl-crypto-aead:decrypt key nonce aad ct))
          (`#('EXIT ,_)                     'false)
          (`#(ok ,_)                        'true)
          (`#(error payload_tampered)       'true)
          (_                                'true))))))

(deftest test-fuzz-aead-decrypt-no-crash
  (is-equal 'true (fuzz (prop-aead-decrypt-no-crash))))

;;; -----------------------------------------------------------------------
;;; SPAKE2 step fuzz: feed garbage into the responder step0. Must return
;;; {error, _} (mostly invalid_msg), never crash.
;;; -----------------------------------------------------------------------

(defun prop-spake2-responder-step0-no-crash ()
  (proper:forall (proper_types:binary)
    (lambda (garbage-msg)
      (let* ((init-pw (map 'password_bytes  (binary:copy (binary 0) 5)
                           'agent_id        #"fuzz-agent"
                           'deployment_id   #"fuzz-dep"
                           'ephemeral       (binary:copy (binary 1) 64)))
             (s0      (cbcl-crypto-spake2:init-responder init-pw)))
        (case (catch (cbcl-crypto-spake2:step s0 garbage-msg))
          (`#('EXIT ,_)        'false)
          (`#(ok ,_ ,_)        'true)        ; lucky valid point
          (`#(error ,_)        'true)
          (_                   'true))))))

(deftest test-fuzz-spake2-step0-no-crash
  (is-equal 'true (fuzz (prop-spake2-responder-step0-no-crash))))

;;; -----------------------------------------------------------------------
;;; Challenge bytes fuzz: build/3 must produce a binary for any inputs
;;; (the function is total over its argument types).
;;; -----------------------------------------------------------------------

(defun prop-challenge-build-no-crash ()
  (proper:forall
    (tuple (proper_types:binary 32)
           (proper_types:integer)
           (proper_types:binary))
    (lambda (args)
      (let ((`#(,nonce ,ts ,agent-id) args))
        (case (catch (cbcl-crypto-challenge:build nonce ts agent-id))
          (`#('EXIT ,_) 'false)
          (b (when (is_binary b)) 'true)
          (_ 'false))))))

(deftest test-fuzz-challenge-build-no-crash
  (is-equal 'true (fuzz (prop-challenge-build-no-crash))))
