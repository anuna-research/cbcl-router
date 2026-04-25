;;;; Effectful shell: Cowboy 2.x WebSocket handler for /auth/v1/enroll/initiate.
;;;; Owns I/O, JSON+base64 framing, the 10s idle timer, and drives the
;;;; functional state machine in cbcl-auth-shell-enrollment.

(defmodule cbcl-auth-shell-ws-handler
  (export
    (init 2)
    (websocket_init 1)
    (websocket_handle 2)
    (websocket_info 2)
    (terminate 3)))

;;; The 10s inactivity timeout (REQ-006/CON-006) is enforced by Cowboy via
;;; the idle_timeout option set in init/2.

(defun init (req _opts)
  (let ((deployment-id (deployment-id)))
    (tuple 'cowboy_websocket
           req
           (cbcl-auth-shell-enrollment:init deployment-id)
           (map 'idle_timeout 10000))))

(defun websocket_init (state)
  (tuple 'ok state))

;;; Incoming text frame — decode JSON, base64-decode binary fields, drive
;;; the enrollment state machine.
(defun websocket_handle (frame state)
  (case frame
    (`#(text ,bytes)
      (case (decode-frame bytes)
        ((tuple 'error code)
          (reply-error state code #"frame decode failed"))
        ((tuple 'ok parsed)
          (drive parsed state))))
    (`#(binary ,_)
      (reply-error state #"PROTOCOL_VIOLATION" #"binary frames not supported"))
    (`#(ping ,payload)
      (tuple (list `#(pong ,payload)) state))
    (_ (tuple 'ok state))))

(defun websocket_info (_info state)
  (tuple 'ok state))

(defun terminate (_reason _req state)
  (cbcl-auth-shell-enrollment:close state)
  'ok)

;;; -------------------------------------------------------------------------
;;; Frame plumbing
;;; -------------------------------------------------------------------------

(defun drive (frame-map state)
  (case (cbcl-auth-shell-enrollment:handle-frame state frame-map)
    ((tuple 'ok reply session-1)
      (tuple (list `#(text ,(encode-frame reply))) session-1))
    ((tuple 'done reply _result)
      (tuple (list `#(text ,(encode-frame reply))
                   `#(close 1000 #""))
             state))
    ((tuple 'error code reason)
      (reply-error state code (atom-to-bin reason)))))

(defun reply-error (state code message)
  (let ((err (map 'type    'error
                  'code    code
                  'message message)))
    (tuple (list `#(text ,(encode-frame err))
                 `#(close 1000 #""))
           state)))

;;; -------------------------------------------------------------------------
;;; JSON ↔ frame map
;;; -------------------------------------------------------------------------
;;; Wire format (CON-006): JSON object with 'type' field. Binary payloads
;;; (msg_a, msg_b, mac_a, mac_b, ciphertext) are base64-encoded as strings.
;;; phrase is a list of 3 BIP39 word strings.

(defun decode-frame (bytes)
  (case (catch (jsx:decode bytes (list 'return_maps)))
    (`#('EXIT ,_)  (tuple 'error #"BAD_JSON"))
    (m (when (is_map m))
      (case (translate-from-wire m)
        ((tuple 'ok parsed) (tuple 'ok parsed))
        (other              other)))
    (_ (tuple 'error #"BAD_JSON"))))

(defun translate-from-wire (m)
  (case (maps:get #"type" m 'undefined)
    ('undefined          (tuple 'error #"MISSING_TYPE"))
    (#"spake2_init"      (decode-spake2-init m))
    (#"agent_confirm"    (decode-binary-frame m 'agent_confirm   #"mac_a"      'mac_a))
    (#"enroll_payload"   (decode-binary-frame m 'enroll_payload  #"ciphertext" 'ciphertext))
    (other               (tuple 'error #"UNKNOWN_TYPE"))))

(defun decode-spake2-init (m)
  (let ((id     (maps:get #"agent_id" m 'undefined))
        (phrase (maps:get #"phrase"   m 'undefined))
        (msg-a-b (maps:get #"msg_a"   m 'undefined)))
    (cond
      ((or (=:= id      'undefined)
           (=:= phrase  'undefined)
           (=:= msg-a-b 'undefined))
        (tuple 'error #"MISSING_FIELDS"))
      ('true
        (case (b64-decode msg-a-b)
          ((tuple 'error _) (tuple 'error #"BAD_MSG_A"))
          ((tuple 'ok msg-a)
            (tuple 'ok (map 'type     'spake2_init
                            'agent_id id
                            'phrase   (bins->strings phrase)
                            'msg_a    msg-a))))))))

(defun decode-binary-frame (m type-atom field-bin field-atom)
  (case (maps:get field-bin m 'undefined)
    ('undefined (tuple 'error #"MISSING_FIELDS"))
    (b
      (case (b64-decode b)
        ((tuple 'error _) (tuple 'error #"BAD_FIELD"))
        ((tuple 'ok bytes)
          (tuple 'ok (map 'type type-atom field-atom bytes)))))))

(defun encode-frame (frame)
  (jsx:encode (translate-to-wire frame)))

(defun translate-to-wire (frame)
  (let ((t (maps:get 'type frame)))
    (case t
      ('spake2_resp
        (map #"type"  #"spake2_resp"
             #"msg_b" (b64-encode (maps:get 'msg_b frame))))
      ('router_confirm
        (map #"type"  #"router_confirm"
             #"mac_b" (b64-encode (maps:get 'mac_b frame))))
      ('enroll_ack
        (map #"type"       #"enroll_ack"
             #"ciphertext" (b64-encode (maps:get 'ciphertext frame))))
      ('error
        (map #"type"    #"error"
             #"code"    (atom-to-bin (maps:get 'code    frame))
             #"message" (let ((m (maps:get 'message frame))) m))))))

;;; -------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------

(defun deployment-id ()
  (case (application:get_env 'cbcl_router 'deployment_id)
    (`#(ok ,v) v)
    (_         #"cbcl-router:default")))

(defun bins->strings (l)
  (lists:map
    (lambda (w) (erlang:binary_to_list w))
    l))

(defun b64-encode (bytes)
  (base64:encode bytes (map 'mode 'urlsafe 'padding 'false)))

(defun b64-decode (b)
  (case (catch (base64:decode b (map 'mode 'urlsafe 'padding 'false)))
    (`#('EXIT ,_) (tuple 'error 'bad_base64))
    (decoded      (tuple 'ok decoded))))

(defun atom-to-bin (x)
  (cond
    ((is_atom x)   (erlang:atom_to_binary x 'utf8))
    ((is_binary x) x)
    ('true         (erlang:list_to_binary (io_lib:format "~p" (list x))))))
