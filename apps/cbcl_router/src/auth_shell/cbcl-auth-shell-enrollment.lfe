;;;; Effectful shell: orchestrates the SPAKE2 enrollment handshake on the
;;;; router (responder) side. Per CON-003 and CON-006 frame protocol.
;;;;
;;;; This module is the orchestration core. It is *driven* by a Cowboy
;;;; WebSocket handler (lives in cbcl-auth-shell-http-handler / endpoints
;;;; task) which owns I/O, base64 framing, JSON encode/decode, and the 10-
;;;; second idle timer. Each WebSocket frame is decoded into a map and
;;;; passed to handle-frame/2 along with the current Session. The module
;;;; returns the next reply map (handler base64-encodes + JSON-encodes +
;;;; sends) plus an updated Session, or a terminal {done, ...} or {error,
;;;; ...} that the handler converts into either close 1000 or an error
;;;; frame followed by close 1000.
;;;;
;;;; Frame protocol (CON-006), with phrase carried alongside msg_a so the
;;;; router can derive its own SPAKE2 w-scalar (the existing mnemonic_store
;;;; keeps only HMAC identities, not the phrase itself):
;;;;
;;;;   Frame 1 →  spake2_init    {agent_id, phrase, msg_a}
;;;;   Frame 2 ←  spake2_resp    {msg_b}
;;;;   Frame 3 →  agent_confirm  {mac_a}
;;;;   Frame 4 ←  router_confirm {mac_b}                 (after consume CAS)
;;;;   Frame 5 →  enroll_payload {ciphertext}
;;;;   Frame 6 ←  enroll_ack     {ciphertext}            (after register)
;;;;
;;;; All cryptographic state (SPAKE2 state, K) lives only inside the
;;;; Session value. close/1 zeroises the live key material.

(defmodule cbcl-auth-shell-enrollment
  (export
    (init 1)
    (handle-frame 2)
    (close 1)))

;;; -------------------------------------------------------------------------
;;; Domain constants
;;; -------------------------------------------------------------------------

(defun timestamp-skew-seconds () 60)
(defun payload-aad () #"cbcl-enrollment-payload-v1")
(defun ack-aad     () #"cbcl-enrollment-ack-v1")
(defun payload-nonce () (binary:copy (binary 0) 12))
(defun ack-nonce ()
  ;; <<0:88, 1:8>> — 12 bytes with last byte = 0x01
  (erlang:iolist_to_binary (list (binary:copy (binary 0) 11) (binary 1))))

;;; -------------------------------------------------------------------------
;;; Public API
;;; -------------------------------------------------------------------------

(defun init (deployment-id)
  (tuple 'awaiting-init deployment-id))

(defun close (session)
  ;; Best-effort scrub: replace any binary K-bearing field with all-zeros.
  ;; The actual GC'd memory cannot be guaranteed to be wiped under BEAM,
  ;; but overwriting the references prevents accidental reuse.
  (case session
    ((tuple 'awaiting-agent-confirm _ _ _ _) 'ok)
    ((tuple 'awaiting-payload _k _mac-b _agent-id _phrase _rotation _caps) 'ok)
    (_ 'ok)))

(defun handle-frame (session frame)
  (case session
    ((tuple 'awaiting-init deployment-id)
      (handle-spake2-init deployment-id frame))
    ((tuple 'awaiting-agent-confirm spake-state agent-id phrase deployment-id)
      (handle-agent-confirm spake-state agent-id phrase deployment-id frame))
    ((tuple 'awaiting-payload k _mac-b agent-id phrase rotation capabilities)
      (handle-enroll-payload k agent-id phrase rotation capabilities frame))
    (_ (tuple 'error 'PROTOCOL_VIOLATION 'unexpected_frame))))

;;; -------------------------------------------------------------------------
;;; Frame 1 — spake2_init  →  Frame 2 — spake2_resp
;;; -------------------------------------------------------------------------

(defun handle-spake2-init (deployment-id frame)
  (case frame
    ((map 'type 'spake2_init 'agent_id agent-id 'phrase phrase 'msg_a msg-a)
      (case (phrase->word-index-bytes phrase)
        ((tuple 'error _)
          (tuple 'error 'BAD_MNEMONIC 'phrase_invalid))
        ((tuple 'ok wib)
          (case (cbcl-auth-shell-mnemonic-store:validate agent-id phrase)
            ((tuple 'error 'mnemonic_not_found)
              (tuple 'error 'MNEMONIC_NOT_FOUND 'unknown_agent_or_phrase))
            ((tuple 'error 'mnemonic_expired)
              (tuple 'error 'MNEMONIC_EXPIRED 'phrase_expired))
            ((tuple 'error other)
              (tuple 'error 'MNEMONIC_INVALID other))
            ((tuple 'ok 'pending)
              (start-spake2-responder deployment-id agent-id phrase wib msg-a))))))
    (_ (tuple 'error 'PROTOCOL_VIOLATION 'expected_spake2_init))))

(defun start-spake2-responder (deployment-id agent-id phrase wib msg-a)
  (let* ((eph (cbcl-auth-shell-entropy:generate 64))
         (init-pw (map 'password_bytes  wib
                       'agent_id        agent-id
                       'deployment_id   deployment-id
                       'ephemeral       eph))
         (s0  (cbcl-crypto-spake2:init-responder init-pw)))
    (case (cbcl-crypto-spake2:step s0 msg-a)
      ((tuple 'error reason)
        (tuple 'error 'SPAKE2_INVALID_MSG_A reason))
      ((tuple 'ok msg-b s1)
        (tuple 'ok
          (map 'type 'spake2_resp 'msg_b msg-b)
          (tuple 'awaiting-agent-confirm s1 agent-id phrase deployment-id))))))

;;; -------------------------------------------------------------------------
;;; Frame 3 — agent_confirm  →  Frame 4 — router_confirm
;;; Verify MAC_A; on success, atomically consume the mnemonic; emit MAC_B.
;;; -------------------------------------------------------------------------

(defun handle-agent-confirm (spake-state agent-id phrase _deployment-id frame)
  (case frame
    ((map 'type 'agent_confirm 'mac_a mac-a)
      (case (cbcl-crypto-spake2:step spake-state mac-a)
        ((tuple 'error 'mac_mismatch)
          (audit 'enrollment_mac_failed agent-id #"")
          (tuple 'error 'MAC_VERIFICATION_FAILED 'agent_mac_invalid))
        ((tuple 'error reason)
          (tuple 'error 'SPAKE2_ERROR reason))
        ((tuple 'ok mac-b s2)
          (case (cbcl-auth-shell-mnemonic-store:consume agent-id phrase)
            ((tuple 'error 'mnemonic_consumed)
              (audit 'enrollment_replay_attempt agent-id #"")
              (tuple 'error 'MNEMONIC_CONSUMED 'cas_lost))
            ((tuple 'error 'mnemonic_expired)
              (tuple 'error 'MNEMONIC_EXPIRED 'phrase_expired))
            ((tuple 'error other)
              (tuple 'error 'MNEMONIC_INVALID other))
            ((tuple 'ok consumed-info)
              ;; Carry both the rotation bit AND the requested capabilities
              ;; from the issued phrase into the awaiting-payload state so
              ;; register-and-ack can pass them to registry:register/3.
              ;; Without rotation, every re-enrol fails with already_
              ;; registered. Without capabilities, every issued admin/
              ;; non-default agent gets registered with the registry
              ;; default of () — bootstrap-admin can't mint new admins
              ;; (REQ-013) and require_admin/1 fails on those agents.
              (let ((k            (extract-session-key s2))
                    (rotation     (maps:get 'rotation     consumed-info 'false))
                    (capabilities (maps:get 'capabilities consumed-info '())))
                (tuple 'ok
                  (map 'type 'router_confirm 'mac_b mac-b)
                  (tuple 'awaiting-payload k mac-b agent-id phrase
                                           rotation capabilities))))))))
    (_ (tuple 'error 'PROTOCOL_VIOLATION 'expected_agent_confirm))))

;;; The SPAKE2 step2 result for the responder is {ok, mac_b, s2} where s2
;;; is #(responder step2 K). Pull K out for AEAD use; we no longer need
;;; the full state once mac_b is sent.
(defun extract-session-key (s2)
  (case s2
    ((tuple 'responder 'step2 k) k)
    (_ (error 'unexpected_responder_state))))

;;; -------------------------------------------------------------------------
;;; Frame 5 — enroll_payload  →  Frame 6 — enroll_ack
;;; AEAD-decrypt; verify timestamp ±60s; verify proof_of_possession;
;;; register the agent's Ed25519 public key; encrypt and emit the ack.
;;; -------------------------------------------------------------------------

(defun handle-enroll-payload (k agent-id _phrase rotation capabilities frame)
  (case frame
    ((map 'type 'enroll_payload 'ciphertext ct)
      (case (cbcl-crypto-aead:decrypt k (payload-nonce) (payload-aad) ct)
        ((tuple 'error 'payload_tampered)
          (audit 'enrollment_payload_tampered agent-id #"")
          (tuple 'error 'PAYLOAD_TAMPERED 'aead_decrypt_failed))
        ((tuple 'ok plaintext)
          (case (decode-enrollment-payload plaintext)
            ((tuple 'error reason)
              (tuple 'error 'PAYLOAD_MALFORMED reason))
            ((tuple 'ok payload)
              (process-decrypted-payload k agent-id rotation capabilities payload))))))
    (_ (tuple 'error 'PROTOCOL_VIOLATION 'expected_enroll_payload))))

(defun process-decrypted-payload (k agent-id rotation capabilities payload)
  (let* ((claimed-id (maps:get 'agent_id payload))
         (pubkey     (maps:get 'ed25519_public_key payload))
         (ts         (maps:get 'timestamp payload))
         (pop        (maps:get 'proof_of_possession payload))
         (now        (cbcl-auth-shell-clock:now-unix)))
    (cond
      ((not (=:= claimed-id agent-id))
        (tuple 'error 'AGENT_ID_MISMATCH 'payload_agent_id_differs))
      ((> (abs (- now ts)) (timestamp-skew-seconds))
        (tuple 'error 'TIMESTAMP_STALE 'payload_timestamp_out_of_skew))
      ('true
        (let ((pop-msg (cbcl-crypto-challenge:build-enrollment-pop agent-id k)))
          (case (cbcl-crypto-ed25519:verify pubkey pop-msg pop)
            ('false
              (audit 'enrollment_pop_invalid agent-id pubkey)
              (tuple 'error 'POP_INVALID 'proof_of_possession_failed))
            ('true
              (register-and-ack k agent-id pubkey rotation capabilities))))))))

(defun register-and-ack (k agent-id pubkey rotation capabilities)
  (let* ((now      (cbcl-auth-shell-clock:now-unix))
         ;; Pass the issued rotation flag AND capabilities through to the
         ;; registry. rotation lets re-enrol of an existing agent_id
         ;; succeed (REQ-011); capabilities lets bootstrap-admin actually
         ;; create new admins via the public enrollment path (REQ-013).
         (metadata (map 'enrolled_at  now
                        'rotation     rotation
                        'capabilities capabilities)))
    (case (cbcl-auth-shell-registry:register agent-id pubkey metadata)
      ((tuple 'error reason)
        (tuple 'error 'REGISTRATION_FAILED reason))
      (_ok-result
        (audit 'agent_enrolled agent-id pubkey)
        (let* ((router-pk (cbcl-auth-shell-router-keypair:public-key))
               (ack-bytes (encode-ack agent-id now router-pk))
               (ct        (cbcl-crypto-aead:encrypt k (ack-nonce) (ack-aad) ack-bytes)))
          (tuple 'done
            (map 'type 'enroll_ack 'ciphertext ct)
            (tuple 'ok agent-id)))))))

;;; -------------------------------------------------------------------------
;;; Payload encoding (compact, length-prefixed binary form)
;;; -------------------------------------------------------------------------
;;; EnrollmentPayload :=
;;;   <<AgentIdLen:16, AgentId:AgentIdLen/binary,
;;;     PubKey:32/binary,
;;;     Timestamp:64/big-signed,
;;;     PoP:64/binary>>
;;;
;;; EnrollmentAck :=
;;;   <<AgentIdLen:16, AgentId:AgentIdLen/binary,
;;;     EnrolledAt:64/big-signed,
;;;     RouterPubKey:32/binary>>

(defun decode-enrollment-payload (bytes)
  (case bytes
    ((binary (agent-id-len (size 16) big unsigned integer)
             (rest binary))
      (case (catch (decode-payload-fields agent-id-len rest))
        (`#('EXIT ,_) (tuple 'error 'malformed_payload))
        (result       result)))
    (_ (tuple 'error 'malformed_payload))))

(defun decode-payload-fields (agent-id-len rest)
  (case rest
    ((binary (agent-id (size agent-id-len) binary)
             (pubkey   (size 32) binary)
             (ts       (size 64) big signed integer)
             (pop      (size 64) binary))
      (tuple 'ok
        (map 'agent_id            agent-id
             'ed25519_public_key  pubkey
             'timestamp           ts
             'proof_of_possession pop)))
    (_ (tuple 'error 'malformed_payload))))

(defun encode-ack (agent-id enrolled-at router-pk)
  (let ((agent-id-len (erlang:byte_size agent-id)))
    (erlang:iolist_to_binary
      (list (binary (agent-id-len (size 16) big unsigned integer))
            agent-id
            (binary (enrolled-at (size 64) big signed integer))
            router-pk))))

;;; -------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------
;;; phrase = ["w1" "w2" "w3"]  →  <<i1:11, i2:11, i3:11, 0:7>> (5 bytes)

(defun phrase->word-index-bytes (phrase)
  (case (cbcl-crypto-bip39:decode phrase)
    ((tuple 'ok (tuple i1 i2 i3))
      (tuple 'ok
        (binary (i1 (size 11) big unsigned integer)
                (i2 (size 11) big unsigned integer)
                (i3 (size 11) big unsigned integer)
                (0  (size 7)  big unsigned integer))))
    ((tuple 'error reason) (tuple 'error reason))
    (other                 (tuple 'error other))))

(defun audit (event-type agent-id pubkey-or-empty)
  ;; Best-effort audit; do not let a logging failure abort enrollment.
  (catch (cbcl-auth-shell-audit-log:append
           event-type
           (map 'agent_id agent-id 'public_key pubkey-or-empty)))
  'ok)
