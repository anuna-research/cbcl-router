;;;; Pure core: signed-member wire frame codec (SPEC-012 v0.5.2; REQ-001,
;;;; CON-001, ADR-006). No I/O. Framing only — Ed25519 is composed by callers
;;;; via cbcl-crypto-ed25519.
;;;;
;;;; Wire frame:  len(4) ‖ seq(8) ‖ payload ‖ sig(64)
;;;;   len :: uint32 big-endian = byte_size(payload)
;;;;   seq :: uint64 big-endian = per-connection monotonic frame sequence
;;;;   sig :: 64-byte PureEd25519 signature over the envelope (not the wire)

(defmodule cbcl-signed-frame
  (export
    (encode 3)
    (decode 1)
    (envelope 6)))

;; envelope(DsTag, HubId, Audience, Seq, ConnNonce, Payload) -> binary()
;; The domain-separated input the Ed25519 signature covers (NOT the bare
;; payload). Every variable field is length-prefixed (uint32-big ‖ bytes) so
;; no two distinct field assignments can produce identical signed bytes —
;; hub_id ‖ audience cannot be re-split (SPEC-012 ADR-006, REQ-001).
(defun envelope (ds-tag hub-id audience seq conn-nonce payload)
  (binary ((lp ds-tag)    binary)
          ((lp hub-id)     binary)
          ((lp audience)   binary)
          (seq (size 64) big unsigned)
          ((lp conn-nonce) binary)
          ((lp payload)    binary)))

;; length-prefix a field: uint32-big-endian length ‖ bytes
(defun lp (bin)
  (binary ((byte_size bin) (size 32) big unsigned)
          (bin binary)))

;; encode(Seq, Payload, Sig) -> binary()
(defun encode (seq payload sig)
  (binary ((byte_size payload) (size 32) big unsigned)
          (seq (size 64) big unsigned)
          (payload binary)
          (sig binary)))

;; decode(Frame) -> {ok, #{seq, payload, sig}} | {error, Reason}
;; Reasons: short-header (< 12-byte len+seq header), truncated-body
;; (payload+sig bytes ≠ declared len + 64).
(defun decode (frame)
  (case frame
    ((binary (len (size 32) big unsigned)
             (seq (size 64) big unsigned)
             (body binary))
     (if (=:= (byte_size body) (+ len 64))
       (case body
         ((binary (payload (size len) binary)
                  (sig (size 64) binary))
          (tuple 'ok (map 'seq seq 'payload payload 'sig sig))))
       (tuple 'error 'truncated-body)))
    (_
     (tuple 'error 'short-header))))
