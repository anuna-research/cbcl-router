;;;; Unit tests for cbcl-signed-frame (SPEC-012 v0.5.2; REQ-001, CON-001, ADR-006).
;;;;
;;;; Pure codec for the signed-member wire frame and the domain-separated
;;;; signing envelope. No I/O. Crypto (Ed25519) is composed by callers via
;;;; cbcl-crypto-ed25519; this module owns framing only.
;;;;
;;;; Wire frame  : len(4) ‖ seq(8) ‖ payload ‖ sig(64)   (len = byte_size(payload))
;;;; Envelope    : lp(DS_TAG) ‖ lp(hub_id) ‖ lp(audience) ‖ seq(8) ‖ lp(conn_nonce) ‖ lp(payload)
;;;;               where lp(x) = len(4,big-endian) ‖ x   (unambiguous TLV framing)

(defmodule cbcl-signed-frame-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Fixtures
;;; -----------------------------------------------------------------------

(defun a-payload () #"(tell @room \"hi\")")
(defun a-sig () (binary:copy (binary 9) 64))

;; n random bytes (0..255 each); n may be 0
(defun rand-bytes (n)
  (binary:list_to_bin
    (lists:map (lambda (_) (- (rand:uniform 256) 1)) (lists:seq 1 n))))

;;; -----------------------------------------------------------------------
;;; encode/decode round-trip preserves seq, payload, and signature
;;; -----------------------------------------------------------------------

(deftest test-frame-roundtrip
  (let* ((seq 7)
         (wire (cbcl-signed-frame:encode seq (a-payload) (a-sig)))
         (`#(ok ,decoded) (cbcl-signed-frame:decode wire)))
    (is-equal seq        (mref decoded 'seq))
    (is-equal (a-payload) (mref decoded 'payload))
    (is-equal (a-sig)     (mref decoded 'sig))))

;;; -----------------------------------------------------------------------
;;; decode rejects a frame too short to even hold the len(4)+seq(8) header
;;; -----------------------------------------------------------------------

(deftest test-decode-short-header
  (is-equal #(error short-header)
            (cbcl-signed-frame:decode #"only9byte")))

;;; -----------------------------------------------------------------------
;;; decode rejects a frame whose body ≠ declared payload-len + sig(64)
;;; (truncated signature, or payload shorter/longer than len)
;;; -----------------------------------------------------------------------

(deftest test-decode-truncated-body
  ;; header declares a 5-byte payload, but body carries only "hi" + short sig
  (let ((bad (binary (5 (size 32) big unsigned)
                     (1 (size 64) big unsigned)
                     (#"hi" binary))))
    (is-equal #(error truncated-body)
              (cbcl-signed-frame:decode bad))))

;;; -----------------------------------------------------------------------
;;; envelope: unambiguous framing — no two distinct field assignments
;;; produce identical signed bytes (ADR-006, round-2 NB1). hub_id ‖ audience
;;; must not be re-splittable: ("hubA","room1") ≠ ("hub","Aroom1").
;;; -----------------------------------------------------------------------

(deftest test-envelope-no-resplit
  (let ((e1 (cbcl-signed-frame:envelope #"v1" #"hubA" #"room1" 1 #"nonce" #"p"))
        (e2 (cbcl-signed-frame:envelope #"v1" #"hub"  #"Aroom1" 1 #"nonce" #"p")))
    (is-not-equal e1 e2)))

;;; envelope is deterministic: identical inputs → identical bytes
(deftest test-envelope-deterministic
  (is-equal (cbcl-signed-frame:envelope #"v1" #"hub" #"room" 9 #"n" #"pay")
            (cbcl-signed-frame:envelope #"v1" #"hub" #"room" 9 #"n" #"pay")))

;;; envelope binds seq — a different seq yields different signed bytes (freshness)
(deftest test-envelope-binds-seq
  (is-not-equal (cbcl-signed-frame:envelope #"v1" #"hub" #"room" 1 #"n" #"pay")
                (cbcl-signed-frame:envelope #"v1" #"hub" #"room" 2 #"n" #"pay")))

;;; -----------------------------------------------------------------------
;;; property: encode→decode round-trips for 1000 random (seq, payload, sig)
;;; including empty payloads. Discharges the codec's "property-tested" criterion.
;;; -----------------------------------------------------------------------

(deftest test-frame-roundtrip-property
  (lists:foreach
    (lambda (_)
      (let* ((seq     (- (rand:uniform 18446744073709551616) 1)) ; 0 .. 2^64-1
             (payload (rand-bytes (- (rand:uniform 201) 1)))     ; 0 .. 200 bytes
             (sig     (rand-bytes 64))
             (`#(ok ,d) (cbcl-signed-frame:decode
                          (cbcl-signed-frame:encode seq payload sig))))
        (is-equal seq     (mref d 'seq))
        (is-equal payload (mref d 'payload))
        (is-equal sig     (mref d 'sig))))
    (lists:seq 1 1000)))
