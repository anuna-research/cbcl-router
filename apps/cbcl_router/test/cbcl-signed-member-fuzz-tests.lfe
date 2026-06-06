;;;; Tier-1 crypto fuzz/property suite for the signed-member inbound wire
;;;; (SPEC-012 §6 "Crypto fuzz/property"). The invariant under test:
;;;;
;;;;   For ANY adversarially-produced frame the attacker (who does NOT hold the
;;;;   private key) can construct — random bytes, a forged signature, a flipped
;;;;   payload/seq byte, a substituted signature, or a replayed frame — the
;;;;   verifier NEVER returns {ok, ...}. Genuine frames signed by the real key
;;;;   always verify. "No verify-and-pass on malformed/forged input."
;;;;
;;;; This is a bounded property run (fast, deterministic-random). Scale ITERS via
;;;; the CBCL_FUZZ_ITERS env for a long soak (the spec's >=30min coverage run);
;;;; default keeps the eunit pass quick.

(defmodule cbcl-signed-member-fuzz-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun iters ()
  (case (os:getenv "CBCL_FUZZ_ITERS")
    ('false 2000)
    (s      (list_to_integer s))))

(defun kp () (cbcl-crypto-ed25519:keygen (binary:copy (binary 5) 32)))
(defun rverify () (lambda (pk e s) (cbcl-crypto-ed25519:verify pk e s)))
(defun rcpt () (lambda (_p) #"bob"))        ; fixed audience: isolates the crypto layer
(defun ds () (cbcl-frame-verify:ds-tag))

(defun rbytes (n)
  (binary:list_to_bin
    (lists:map (lambda (_) (- (rand:uniform 256) 1)) (lists:seq 1 n))))

;; a genuine wire frame for seq, signed by sk over a random payload
(defun genuine (sk seq)
  (let* ((payload (rbytes (+ 1 (rand:uniform 64))))
         (env     (cbcl-signed-frame:envelope (ds) #"hub" #"bob" seq #"nonce" payload)))
    (tuple payload (cbcl-signed-frame:encode seq payload (cbcl-crypto-ed25519:sign sk env)))))

(defun flip0 (bin)
  (case bin
    (#"" #"")
    (_ (let ((b0 (binary:first bin)))
         (binary:list_to_bin
           (cons (band (bxor b0 1) 255)
                 (binary_to_list (binary:part bin 1 (- (byte_size bin) 1)))))))))

(defun ctx (pk last)
  (map 'hub_id #"hub" 'conn_nonce #"nonce" 'pubkey pk 'last_seq last))

;; verify-inbound must NOT return {ok,...} for an adversarial wire
(defun refute-ok (c wire)
  (case (cbcl-frame-verify:verify-inbound c wire (rverify) (rcpt))
    ((tuple 'ok _ _) (error (tuple 'forged-frame-verified wire)))
    (_ 'ok)))

;;; -----------------------------------------------------------------------
;;; genuine frames always verify; the full adversarial battery never does
;;; -----------------------------------------------------------------------

(deftest fuzz-genuine-pass-adversarial-fail
  (let ((`#(,pk ,sk) (kp)))
    (lists:foreach
      (lambda (i)
        ;; genuine frame at seq i verifies (key possession + integrity)
        (let* ((`#(,_p ,wire) (genuine sk i))
               (res (cbcl-frame-verify:verify-inbound (ctx pk (- i 1)) wire (rverify) (rcpt))))
          (case res
            ((tuple 'ok _ _) 'ok)
            (_ (error (tuple 'genuine-rejected res)))))
        ;; --- adversarial mutations of a genuine frame at seq i ---
        (let* ((`#(,payload ,_w) (genuine sk i))
               (env  (cbcl-signed-frame:envelope (ds) #"hub" #"bob" i #"nonce" payload))
               (sig  (cbcl-crypto-ed25519:sign sk env))
               (c    (ctx pk (- i 1))))
          ;; 1. forged signature (random 64 bytes)
          (refute-ok c (cbcl-signed-frame:encode i payload (rbytes 64)))
          ;; 2. flipped payload byte, original signature
          (refute-ok c (cbcl-signed-frame:encode i (flip0 payload) sig))
          ;; 3. tampered seq, original signature (envelope seq differs)
          (refute-ok c (cbcl-signed-frame:encode (+ i 7) payload sig))
          ;; 4. zero (unsigned) signature
          (refute-ok c (cbcl-signed-frame:encode i payload (binary:copy (binary 0) 64)))
          ;; 5. random garbage wire bytes
          (refute-ok c (rbytes (rand:uniform 200)))))
      (lists:seq 1 (iters)))))

;;; -----------------------------------------------------------------------
;;; signature substitution: a valid signature from frame A on frame B's payload
;;; -----------------------------------------------------------------------

(deftest fuzz-signature-substitution-rejected
  (let ((`#(,pk ,sk) (kp)))
    (lists:foreach
      (lambda (i)
        (let* ((`#(,pa ,_wa) (genuine sk i))
               (`#(,pb ,_wb) (genuine sk i))
               (ea  (cbcl-signed-frame:envelope (ds) #"hub" #"bob" i #"nonce" pa))
               (siga (cbcl-crypto-ed25519:sign sk ea)))
          ;; A's signature on B's payload (when they differ) must not verify
          (case (=:= pa pb)
            ('true 'ok)
            ('false (refute-ok (ctx pk (- i 1))
                               (cbcl-signed-frame:encode i pb siga))))))
      (lists:seq 1 (iters)))))

;;; -----------------------------------------------------------------------
;;; replay: a genuine frame replayed at-or-below the high-water mark is rejected
;;; -----------------------------------------------------------------------

(deftest fuzz-replay-rejected
  (let ((`#(,pk ,sk) (kp)))
    (lists:foreach
      (lambda (i)
        (let ((`#(,_p ,wire) (genuine sk i)))
          ;; ctx already advanced past seq i → replay of seq i is stale
          (refute-ok (ctx pk i) wire)))
      (lists:seq 1 (iters)))))
