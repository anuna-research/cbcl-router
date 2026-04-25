;;;; Pure core: SPAKE2 state machine on Ristretto255 (RFC 9382 framing).
;;;; Initiator (agent) and responder (router) roles. HKDF password derivation,
;;;; transcript hash, MAC computation and verification.
;;;; No I/O. No shared state. Deterministic given inputs.
;;;;
;;;; Password :: #{
;;;;   password_bytes  => binary(5),    % 3-word index encoding <<i1:11,i2:11,i3:11,0:7>>
;;;;   agent_id        => binary(),     % UTF-8 idA
;;;;   deployment_id   => binary(),     % UTF-8; idB = "cbcl-router:" ++ deployment_id
;;;;   ephemeral       => binary(64)    % shell-supplied CSPRNG; reduced to scalar mod L
;;;; }
;;;;
;;;; Handshake (3 step calls each side):
;;;;
;;;;   Initiator                              Responder
;;;;   ---------                              ---------
;;;;   step(s0,<<>>)   -> {ok,msg_A,s1}
;;;;                                          step(s0,msg_A) -> {ok,msg_B,s1}
;;;;   step(s1,msg_B)  -> {ok,mac_A,s2}
;;;;                                          step(s1,mac_A) -> {ok,mac_B,s2}
;;;;   step(s2,mac_B)  -> {ok,K}
;;;;                                          step(s2,<<>>)  -> {ok,K}

(defmodule cbcl-crypto-spake2
  (export
    (init-initiator 1)
    (init-responder 1)
    (step 2)))

;;; -------------------------------------------------------------------------
;;; Constants — M and N nothing-up-my-sleeve generators
;;; -------------------------------------------------------------------------
;;; SPAKE2 + Ristretto Curve25519 reference strings (Brian Warner's pyspake2,
;;; aligned with the CFRG SPAKE2 draft). Memoised in the process dictionary;
;;; this is still pure with respect to inputs since the result is deterministic.

(defun m-point ()
  (case (erlang:get 'cbcl_spake2_M)
    ('undefined
      (let ((pt (enacl:ristretto255_from_hash
                  (crypto:hash 'sha512
                    #"SPAKE2 M Ristretto Curve25519 SHA-512 Hash v1"))))
        (erlang:put 'cbcl_spake2_M pt)
        pt))
    (pt pt)))

(defun n-point ()
  (case (erlang:get 'cbcl_spake2_N)
    ('undefined
      (let ((pt (enacl:ristretto255_from_hash
                  (crypto:hash 'sha512
                    #"SPAKE2 N Ristretto Curve25519 SHA-512 Hash v1"))))
        (erlang:put 'cbcl_spake2_N pt)
        pt))
    (pt pt)))

;;; -------------------------------------------------------------------------
;;; HKDF-SHA256 (RFC 5869). Output up to 64 bytes (two expand blocks).
;;; -------------------------------------------------------------------------

(defun hkdf-sha256 (ikm salt info len)
  (let* ((salt-key (if (=:= salt #"")
                     (binary:copy #"\x00" 32)
                     salt))
         (prk  (crypto:mac 'hmac 'sha256 salt-key ikm))
         (t1   (crypto:mac 'hmac 'sha256 prk
                 (erlang:iolist_to_binary (list info #"\x01"))))
         (t2   (crypto:mac 'hmac 'sha256 prk
                 (erlang:iolist_to_binary (list t1 info #"\x02"))))
         (okm  (erlang:iolist_to_binary (list t1 t2))))
    (binary:part okm 0 len)))

;;; -------------------------------------------------------------------------
;;; Password scalar (REQ-005)
;;; -------------------------------------------------------------------------
;;; w_bytes = HKDF(ikm=word_index_bytes, salt="cbcl-spake2-salt-v1",
;;;                info="cbcl-spake2-password-v1", len=64)
;;; w       = w_bytes mod L  (Ristretto255 group order)
;;; Reducing 64 uniform bytes mod L gives bias < 2^-128.

(defun derive-w (password-bytes)
  (let* ((w-bytes  (hkdf-sha256 password-bytes
                                #"cbcl-spake2-salt-v1"
                                #"cbcl-spake2-password-v1"
                                64))
         (w-scalar (enacl:ristretto255_scalar_reduce w-bytes)))
    (tuple w-scalar w-bytes)))

;;; -------------------------------------------------------------------------
;;; Transcript framing (RFC 9382 length-prefixed concatenation)
;;; -------------------------------------------------------------------------
;;;   lv(x)      = le64(len(x)) || x
;;;   transcript = SHA256(lv(idA) || lv(idB) || lv(msg_A) || lv(msg_B)
;;;                       || lv(K_spake2) || lv(w_bytes))
;;;   K          = HKDF-SHA256(ikm=transcript, salt="",
;;;                            info="cbcl-session-key-v1", len=32)
;;;   MAC_A      = HMAC-SHA256(K, "cbcl-agent-confirm"  || transcript)
;;;   MAC_B      = HMAC-SHA256(K, "cbcl-router-confirm" || transcript)

(defun lv (bytes)
  (let ((len (erlang:byte_size bytes)))
    (erlang:iolist_to_binary
      (list (binary (len (size 64) little unsigned integer)) bytes))))

(defun compute-transcript (id-a id-b msg-a msg-b k-spake2 w-bytes)
  (crypto:hash 'sha256
    (erlang:iolist_to_binary
      (list (lv id-a) (lv id-b)
            (lv msg-a) (lv msg-b)
            (lv k-spake2) (lv w-bytes)))))

(defun derive-session-key (transcript)
  (hkdf-sha256 transcript #"" #"cbcl-session-key-v1" 32))

(defun compute-mac-a (k transcript)
  (crypto:mac 'hmac 'sha256 k
    (erlang:iolist_to_binary (list #"cbcl-agent-confirm" transcript))))

(defun compute-mac-b (k transcript)
  (crypto:mac 'hmac 'sha256 k
    (erlang:iolist_to_binary (list #"cbcl-router-confirm" transcript))))

;;; Constant-time equality. crypto:hash_equals/2 is the OTP-provided primitive
;;; and is the single point at which timing leaks must be avoided here.
(defun ct-equal? (a b)
  (and (=:= (erlang:byte_size a) (erlang:byte_size b))
       (crypto:hash_equals a b)))

;;; -------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------
;;;
;;; State tuple shapes (all internal — callers should not destructure):
;;;
;;;   #(initiator step0 W WBytes X     AgentId IdB)
;;;   #(initiator step1 W WBytes X MsgA AgentId IdB)
;;;   #(initiator step2 K Transcript)
;;;
;;;   #(responder step0 W WBytes Y     AgentId IdB)
;;;   #(responder step1 K Transcript MacB)
;;;   #(responder step2 K)

(defun init-initiator (password-map)
  (let* ((pw-bytes  (maps:get 'password_bytes password-map))
         (agent-id  (maps:get 'agent_id password-map))
         (dep-id    (maps:get 'deployment_id password-map))
         (eph-bytes (maps:get 'ephemeral password-map))
         (id-b      (erlang:iolist_to_binary (list #"cbcl-router:" dep-id)))
         (w-pair    (derive-w pw-bytes))
         (w-scalar  (element 1 w-pair))
         (w-bytes   (element 2 w-pair))
         (x-scalar  (enacl:ristretto255_scalar_reduce eph-bytes)))
    (tuple 'initiator 'step0 w-scalar w-bytes x-scalar agent-id id-b)))

(defun init-responder (password-map)
  (let* ((pw-bytes  (maps:get 'password_bytes password-map))
         (agent-id  (maps:get 'agent_id password-map))
         (dep-id    (maps:get 'deployment_id password-map))
         (eph-bytes (maps:get 'ephemeral password-map))
         (id-b      (erlang:iolist_to_binary (list #"cbcl-router:" dep-id)))
         (w-pair    (derive-w pw-bytes))
         (w-scalar  (element 1 w-pair))
         (w-bytes   (element 2 w-pair))
         (y-scalar  (enacl:ristretto255_scalar_reduce eph-bytes)))
    (tuple 'responder 'step0 w-scalar w-bytes y-scalar agent-id id-b)))

;;; -------------------------------------------------------------------------
;;; Step driver
;;; -------------------------------------------------------------------------

(defun step (state msg)
  (case state

    ;; --- Initiator step0: ignore msg, emit msg_A = x*B + w*M ---
    ((tuple 'initiator 'step0 w w-bytes x agent-id id-b)
      (let* ((x-b   (enacl:scalarmult_ristretto255_base x))
             (w-m   (enacl:scalarmult_ristretto255 w (m-point)))
             (msg-a (enacl:ristretto255_add x-b w-m)))
        (tuple 'ok msg-a
          (tuple 'initiator 'step1 w w-bytes x msg-a agent-id id-b))))

    ;; --- Initiator step1: receive msg_B, derive K, emit mac_A ---
    ((tuple 'initiator 'step1 w w-bytes x msg-a agent-id id-b)
      (try
        (let* ((msg-b      msg)
               ;; K_spake2 = x * (msg_B - w*N)
               (w-n        (enacl:scalarmult_ristretto255 w (n-point)))
               (msg-b-adj  (enacl:ristretto255_sub msg-b w-n))
               (k-spake2   (enacl:scalarmult_ristretto255 x msg-b-adj))
               (transcript (compute-transcript agent-id id-b msg-a msg-b k-spake2 w-bytes))
               (k          (derive-session-key transcript))
               (mac-a      (compute-mac-a k transcript)))
          (tuple 'ok mac-a (tuple 'initiator 'step2 k transcript)))
        (catch (_ (tuple 'error 'invalid_msg)))))

    ;; --- Initiator step2: verify mac_B, yield K ---
    ((tuple 'initiator 'step2 k transcript)
      (let ((expected (compute-mac-b k transcript)))
        (if (ct-equal? msg expected)
          (tuple 'ok k)
          (tuple 'error 'mac_mismatch))))

    ;; --- Responder step0: receive msg_A, derive K, emit msg_B ---
    ((tuple 'responder 'step0 w w-bytes y agent-id id-b)
      (try
        (let* ((msg-a      msg)
               ;; msg_B = y*B + w*N
               (y-b        (enacl:scalarmult_ristretto255_base y))
               (w-n        (enacl:scalarmult_ristretto255 w (n-point)))
               (msg-b      (enacl:ristretto255_add y-b w-n))
               ;; K_spake2 = y * (msg_A - w*M)
               (w-m        (enacl:scalarmult_ristretto255 w (m-point)))
               (msg-a-adj  (enacl:ristretto255_sub msg-a w-m))
               (k-spake2   (enacl:scalarmult_ristretto255 y msg-a-adj))
               (transcript (compute-transcript agent-id id-b msg-a msg-b k-spake2 w-bytes))
               (k          (derive-session-key transcript))
               (mac-b      (compute-mac-b k transcript)))
          (tuple 'ok msg-b (tuple 'responder 'step1 k transcript mac-b)))
        (catch (_ (tuple 'error 'invalid_msg)))))

    ;; --- Responder step1: verify mac_A, emit mac_B ---
    ((tuple 'responder 'step1 k transcript mac-b)
      (let ((expected (compute-mac-a k transcript)))
        (if (ct-equal? msg expected)
          (tuple 'ok mac-b (tuple 'responder 'step2 k))
          (tuple 'error 'mac_mismatch))))

    ;; --- Responder step2: yield K (mac_B already returned in step1) ---
    ((tuple 'responder 'step2 k)
      (tuple 'ok k))

    (_ (tuple 'error 'unexpected_state))))
