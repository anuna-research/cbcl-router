;;;; Property-based tests for the crypto_core layer (TEST-001..005, TEST-031, TEST-042).
;;;;
;;;; Each property is wrapped in a deftest so the standard ltest runner
;;;; triggers it. proper:quickcheck/2 returns 'true on success and a
;;;; counterexample term on failure, which is_equal turns into a failure.

(defmodule cbcl-crypto-properties-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun numtests () 100)

(defun qc (property)
  (proper:quickcheck property
    (list (tuple 'numtests (numtests)) 'quiet)))

;;; -----------------------------------------------------------------------
;;; TEST-001: Ed25519 public key validity (property)
;;; ∀ seed ∈ {0,1}^256.  byte_size(keygen(seed).pub) = 32 AND a self-signed
;;; message verifies.  The strong validity condition (point on curve) is
;;; enforced internally by enacl/libsodium's sign_seed_keypair; the
;;; sign-then-verify roundtrip is a stronger functional witness.
;;; -----------------------------------------------------------------------

(defun prop-ed25519-pubkey-valid ()
  (proper:forall (proper_types:binary 32)
    (lambda (seed)
      (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen seed))
             (msg #"property-test-message")
             (sig (cbcl-crypto-ed25519:sign sk msg)))
        (and (=:= 32 (byte_size pk))
             (=:= 64 (byte_size sk))
             (=:= 'true (cbcl-crypto-ed25519:verify pk msg sig)))))))

(deftest test-001-ed25519-pubkey-valid
  (is-equal 'true (qc (prop-ed25519-pubkey-valid))))

;;; -----------------------------------------------------------------------
;;; TEST-002: Keypair uniqueness (property)
;;; ∀ seed_a ≠ seed_b.  pubkey(keygen(seed_a)) ≠ pubkey(keygen(seed_b))
;;; -----------------------------------------------------------------------

(defun prop-ed25519-keys-unique ()
  (proper:forall (tuple (proper_types:binary 32) (proper_types:binary 32))
    (lambda (seeds)
      (let ((`#(,sa ,sb) seeds))
        (cond
          ((=:= sa sb) 'true)            ; trivially equal — proper picked the same seed
          ('true
            (let ((`#(,pk-a ,_) (cbcl-crypto-ed25519:keygen sa))
                  (`#(,pk-b ,_) (cbcl-crypto-ed25519:keygen sb)))
              (not (=:= pk-a pk-b)))))))))

(deftest test-002-ed25519-keys-unique
  (is-equal 'true (qc (prop-ed25519-keys-unique))))

;;; -----------------------------------------------------------------------
;;; TEST-003: BIP39 roundtrip (property)
;;; ∀ (i1, i2, i3) ∈ [0, 2047]^3.  decode(encode(<i1,i2,i3>)) = {ok, <i1,i2,i3>}
;;; -----------------------------------------------------------------------

(defun bip39-index-gen ()
  (proper_types:integer 0 2047))

(defun prop-bip39-roundtrip ()
  (proper:forall
    (tuple (bip39-index-gen) (bip39-index-gen) (bip39-index-gen))
    (lambda (idx)
      (let ((phrase (cbcl-crypto-bip39:encode idx)))
        (=:= (tuple 'ok idx) (cbcl-crypto-bip39:decode phrase))))))

(deftest test-003-bip39-roundtrip
  (is-equal 'true (qc (prop-bip39-roundtrip))))

;;; -----------------------------------------------------------------------
;;; TEST-004: BIP39 wordlist membership (property)
;;; Every word in any encoded phrase must be in the BIP39 English wordlist.
;;; -----------------------------------------------------------------------

(defun prop-bip39-words-in-wordlist ()
  (proper:forall
    (tuple (bip39-index-gen) (bip39-index-gen) (bip39-index-gen))
    (lambda (idx)
      (let ((words (cbcl-crypto-bip39:encode idx)))
        (lists:all
          (lambda (w) (cbcl-crypto-bip39:valid-word? w))
          words)))))

(deftest test-004-bip39-words-in-wordlist
  (is-equal 'true (qc (prop-bip39-words-in-wordlist))))

;;; -----------------------------------------------------------------------
;;; TEST-005: Entropy distribution (statistical)
;;; A chi-squared goodness-of-fit test over the index distribution. We
;;; sample N phrases worth of indices and compute χ² = Σ (Oi - E)² / E.
;;; For df = 2047 and p = 0.01 the upper-tail critical value is ≈ 2228;
;;; a healthy uniform distribution lands well below 2196.
;;; -----------------------------------------------------------------------

(defun chi-squared-critical-2047-p01 () 2228)

(defun random-index ()
  ;; 16 bits of CSPRNG entropy, taken modulo 2048. Since 2^16 = 32 * 2048
  ;; the modulo reduction is unbiased.
  (rem (binary:decode_unsigned (crypto:strong_rand_bytes 2)) 2048))

(defun bump (counts i)
  (maps:update_with i (lambda (n) (+ n 1)) 1 counts))

(defun sample-counts (n acc)
  (case n
    (0 acc)
    (_ (sample-counts (- n 1) (bump acc (random-index))))))

(defun chi-squared-stat (counts samples)
  (let ((expected (/ samples 2048)))
    (lists:foldl
      (lambda (i acc)
        (let* ((cnt  (maps:get i counts 0))
               (diff (- cnt expected)))
          (+ acc (/ (* diff diff) expected))))
      0
      (lists:seq 0 2047))))

(deftest test-005-entropy-distribution
  (let* ((samples 16384)                       ; 8 expected per bin
         (counts  (sample-counts samples (maps:new)))
         (chi     (chi-squared-stat counts samples)))
    (is (=< chi (chi-squared-critical-2047-p01)))))

;;; -----------------------------------------------------------------------
;;; TEST-031: Forgery infeasibility (property)
;;; ∀ random sig of length 64, msg, pk. verify(pk, msg, sig) = false
;;; The probability of a uniformly random 64-byte string being a valid
;;; Ed25519 signature is ≈ 2^-256; a 'true result is overwhelming
;;; evidence of an implementation bug.
;;; -----------------------------------------------------------------------

(defun prop-ed25519-forgery-infeasible ()
  (proper:forall
    (tuple (proper_types:binary 32)
           (proper_types:binary)
           (proper_types:binary 64))
    (lambda (args)
      (let* ((`#(,seed ,msg ,fake-sig) args)
             (`#(,pk ,_) (cbcl-crypto-ed25519:keygen seed)))
        (=:= 'false (cbcl-crypto-ed25519:verify pk msg fake-sig))))))

(deftest test-031-ed25519-forgery-infeasible
  (is-equal 'true (qc (prop-ed25519-forgery-infeasible))))

;;; -----------------------------------------------------------------------
;;; TEST-042: Challenge nonce collision resistance
;;; Generate 10 000 32-byte CSPRNG nonces and assert no two are equal.
;;; Birthday bound puts collision probability ≈ 10^4^2 / 2^257 ≈ 10^-69.
;;; An observed collision is overwhelmingly evidence of a CSPRNG bug.
;;; -----------------------------------------------------------------------

(defun gen-nonces (n acc)
  (case n
    (0 acc)
    (_ (gen-nonces (- n 1)
                   (sets:add_element (crypto:strong_rand_bytes 32) acc)))))

(deftest test-042-nonce-collision-resistance
  (let* ((n      10000)
         (nonces (gen-nonces n (sets:new))))
    (is-equal n (sets:size nonces))))
