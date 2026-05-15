;;;; Cowboy handler for POST /ingress/v1/messages.
;;;;
;;;; Pipeline (mirrors SPEC-001 CON-001):
;;;;   1. Authenticate — extract Authorization, resolve to Principal.
;;;;   2. Read body — must be canonical CBCL (Content-Type: application/cbcl).
;;;;   3. Parse — cbcl-parser:parse-message/1.
;;;;   4. Validate — check dialect known, shape matches (R5, stubbed).
;;;;   5. (SPEC-011) Validate Idempotency-Key header if present.
;;;;   6. Persist — append to receipt log (cbcl-storage).
;;;;   7. Dispatch — hand off to cbcl-dispatcher.
;;;;   8. Respond — 202 with {receipt_id, seq, status, capability, idempotent_replay}
;;;;               or 409 on cross-principal idempotency-key collision.

(defmodule cbcl-ingress-handler
  (export
    (init 2))
  ;; SPEC-011: exported for direct testing of the pure validator without
  ;; spinning up an HTTP server. The function is otherwise an internal
  ;; helper of dispatch-or-fail.
  (export
    (valid-idempotency-key? 1)))

(defun init (req state)
  (let ((method (cowboy_req:method req)))
    (case method
      (#"POST" (handle-post req state))
      (_       (respond 405 #"method-not-allowed" req state)))))

(defun handle-post (req state)
  (case (cbcl-auth:authenticate req)
    ((tuple 'ok principal)
     (handle-post-authenticated req state principal))
    ((tuple 'error reason)
     (respond-problem 401 #"unauthorized" reason req state))))

(defun handle-post-authenticated (req0 state principal)
  (case (cowboy_req:read_body req0)
    ((tuple 'ok body req)
     (case (cbcl-parser:parse-message body)
       ((tuple 'ok message)
        (dispatch-or-fail message body principal req state))
       ((tuple 'error reason)
        (respond-problem 400 #"malformed-cbcl" reason req state))))))

(defun dispatch-or-fail (message body principal req state)
  ;; SPEC-011/REQ-001: extract and validate the Idempotency-Key header.
  ;; A missing header is valid (proceeds with 'undefined). An invalid
  ;; value (empty, too long, non-printable-ASCII) is rejected with 400
  ;; before any state mutation.
  (case (extract-and-validate-idempotency-key req)
    ((tuple 'ok idem)
     (let ((result (cbcl-dispatcher:submit message body principal idem)))
       (case result
         ((tuple 'ok receipt-id seq capability dispatched-to replay)
          (respond-202 receipt-id seq capability dispatched-to replay
                       req state))
         ((tuple 'error 'no-dialect)
          (respond-problem 400 #"no-dialect" 'no-dialect req state))
         ((tuple 'error 'no-content)
          (respond-problem 400 #"no-content" 'no-content req state))
         ((tuple 'error 'verb-not-string)
          (respond-problem 400 #"verb-not-string" 'verb-not-string req state))
         ((tuple 'error 'forbidden)
          (respond-problem 403 #"forbidden" 'authz-reject req state))
         ((tuple 'error 'capacity-exceeded)
          (respond-problem 429 #"capacity-exceeded" 'backpressure req state))
         ((tuple 'error 'idempotency-conflict)
          ;; SPEC-011/REQ-003 case 2: cross-principal collision. Body is
          ;; intentionally minimal — no receipt-id, no principal, no state.
          ;; See TEST-006 for the byte-exact disclosure invariant.
          (respond-idempotency-conflict req state))
         ((tuple 'error reason)
          (respond-problem 500 #"internal" reason req state)))))
    ((tuple 'error 'invalid-idempotency-key)
     (respond-invalid-idempotency-key req state))))

;; SPEC-011/REQ-001 validation. Returns:
;;   {ok, undefined}             — header absent; submission proceeds without key
;;   {ok, KeyBinary}             — header present and valid
;;   {error, invalid-idempotency-key} — header present but malformed
;;
;; Validation rules:
;;   - Length 1..255 bytes (NFR-001).
;;   - Every byte must be printable ASCII 0x21..0x7E (precludes empty,
;;     whitespace, control characters, and non-ASCII bytes).
;;
;; Cowboy's cowboy_req:header/3 returns the default if the header is
;; absent. We use 'undefined as the absent sentinel.
(defun extract-and-validate-idempotency-key (req)
  (case (cowboy_req:header #"idempotency-key" req 'undefined)
    ('undefined (tuple 'ok 'undefined))
    (key (when (is_binary key))
     (case (valid-idempotency-key? key)
       ('true  (tuple 'ok key))
       ('false (tuple 'error 'invalid-idempotency-key))))
    (_ (tuple 'error 'invalid-idempotency-key))))

(defun valid-idempotency-key? (key)
  (let ((len (byte_size key)))
    (cond
      ((=:= len 0) 'false)
      ((> len 255) 'false)
      ('true (all-printable-ascii? key)))))

(defun all-printable-ascii? (bin)
  ;; Every byte must be in 0x21..0x7E inclusive (printable, no space).
  (lists:all
    (lambda (b) (andalso (>= b #x21) (=< b #x7E)))
    (binary_to_list bin)))

;; --------------------------------------------------------------------
;; response helpers
;; --------------------------------------------------------------------

(defun respond-202 (receipt-id seq capability dispatched-to replay req state)
  ;; SPEC-011/REQ-004 + REQ-012 (from SPEC-010, preserved):
  ;;   - body includes idempotent_replay boolean
  ;;   - Location header points at the receipt URI
  ;;   - Cache-Control hints producer-side caching of the idempotency-key
  ;;     → response mapping for 24 hours (NFR-002).
  (let* ((body (jsx:encode (map #"receipt_id"        receipt-id
                                #"seq"               seq
                                #"status"            #"pending"
                                #"capability"        capability
                                #"dispatched_to"     dispatched-to
                                #"idempotent_replay" replay)))
         (location (iolist_to_binary
                    (list #"/receipts/v1/" receipt-id)))
         (headers (map #"content-type"  #"application/json"
                       #"location"      location
                       #"cache-control" #"private, max-age=86400"))
         (req1 (cowboy_req:reply 202 headers body req)))
    (tuple 'ok req1 state)))

;; SPEC-011/REQ-003 case 2: byte-exact constant body for cross-principal
;; idempotency-key collisions. The disclosure invariant tested in TEST-006
;; depends on this body being constant — do NOT add receipt-id, principal,
;; state, or any other field here. If you need to extend, do it via a
;; separate operator-facing endpoint, not this response.
(defun IDEMPOTENCY-CONFLICT-BODY ()
  (jsx:encode (map #"type"
                   #"https://cbcl.dev/problems/idempotency-key-conflict"
                   #"status" 409
                   #"title"  #"idempotency-key-conflict")))

(defun respond-idempotency-conflict (req state)
  (let ((req1 (cowboy_req:reply
                409
                (map #"content-type" #"application/problem+json")
                (IDEMPOTENCY-CONFLICT-BODY)
                req)))
    (tuple 'ok req1 state)))

;; SPEC-011/REQ-001: invalid Idempotency-Key header. Distinct from generic
;; problem responses so the title is stable and machine-readable.
(defun INVALID-IDEMPOTENCY-KEY-BODY ()
  (jsx:encode (map #"type"
                   #"https://cbcl.dev/problems/invalid-idempotency-key"
                   #"status" 400
                   #"title"  #"invalid-idempotency-key")))

(defun respond-invalid-idempotency-key (req state)
  (let ((req1 (cowboy_req:reply
                400
                (map #"content-type" #"application/problem+json")
                (INVALID-IDEMPOTENCY-KEY-BODY)
                req)))
    (tuple 'ok req1 state)))

(defun respond-problem (code type-slug reason req state)
  (let* ((type-uri (iolist_to_binary
                    (list #"https://cbcl.dev/problems/" type-slug)))
         (detail   (iolist_to_binary
                    (io_lib:format "~p" (list reason))))
         (body     (jsx:encode (map #"type"   type-uri
                                    #"status" code
                                    #"detail" detail)))
         (req1     (cowboy_req:reply
                    code
                    (map #"content-type" #"application/problem+json")
                    body
                    req)))
    (tuple 'ok req1 state)))

(defun respond (code body req state)
  (let ((req1 (cowboy_req:reply
                code
                (map #"content-type" #"application/json")
                body
                req)))
    (tuple 'ok req1 state)))
