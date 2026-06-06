;;;; Cowboy handler for POST /ingress/v1/messages.
;;;;
;;;; Pipeline (mirrors SPEC-001 CON-001):
;;;;   1. Authenticate — extract Authorization, resolve to Principal.
;;;;   2. Read body — must be canonical CBCL (Content-Type: application/cbcl).
;;;;   3. Parse — cbcl-parser:parse-message/1.
;;;;   4. Validate — check dialect known, shape matches (R5, stubbed).
;;;;   5. Persist — append to receipt log (cbcl-storage).
;;;;   6. Dispatch — hand off to cbcl-dispatcher.
;;;;   7. Respond — 202 with {receipt_id, seq, status, capability}.

(defmodule cbcl-ingress-handler
  (export
    (init 2)
    (problem-body 3)
    (ratelimit-headers 1)))

;; Maximum ingress body size (REQ-006). Configurable; default 1 MiB.
(defun INGRESS-MAX-BYTES ()
  (application:get_env 'cbcl_router 'ingress_max_bytes 1048576))

(defun init (req state)
  (let ((method (cowboy_req:method req)))
    (case method
      (#"POST" (handle-post req state))
      (_       (respond 405 #"method-not-allowed" req state)))))

;; SPEC-012 REQ-006/CON-005: authenticate the producer by an Ed25519 HTTP
;; Message Signature (RFC 9421) covering the method, target URI, and a RFC 9530
;; content digest of the body. The body is read first (the signature covers its
;; digest); the keyid resolves to an enrolled public key.
(defun handle-post (req0 state)
  ;; bound the ingress body (REQ-006); cowboy returns {more,...} when the body
  ;; exceeds the single-read length — reject rather than crash to a bare 500.
  (case (cowboy_req:read_body req0 (map 'length (INGRESS-MAX-BYTES)))
    ((tuple 'more _data req)
     (reject 413 #"payload-too-large" 'payload-too-large 'oversized req state))
    ((tuple 'ok body req)
     (case (authenticate-sig req body)
       ((tuple 'ok principal nonce)
        ;; REQ-006: single-use nonce replay defence over the (keyid, nonce) pair.
        (case (claim-nonce principal nonce)
          ('ok       (rate-check-and-dispatch body principal req state))
          ('replay   (reject 401 #"replayed" 'nonce-replay 'nonce-replay req state))
          ('no-nonce (reject 401 #"missing-nonce" 'missing-nonce 'missing-nonce req state))))
       ((tuple 'error reason)
        (reject 401 #"unauthorized" reason 'auth-reject req state))))))

;; REQ-006: rate-limit the public door per producer; 429 + RateLimit headers on
;; over-rate (RFC 6585). Fail open if the limiter is unavailable.
(defun rate-check-and-dispatch (body principal req state)
  (case (catch (cbcl-auth-shell-rate-limiter:check_and_bump 'ingress principal))
    ('ok                                       (process-message body principal req state))
    ((tuple 'error (tuple 'cooldown _until))   (respond-rate-limited 1 req state))
    ((tuple 'error 'rate_limited)              (respond-rate-limited 1 req state))
    (_                                         (process-message body principal req state))))

(defun respond-rate-limited (reset req state)
  (cbcl-wire-obs:record_ingress_rejection 'rate-limited)
  (let ((req1 (cowboy_req:reply 429 (ratelimit-headers reset)
                (problem-body 429 #"rate-limited" 'rate-limited) req)))
    (tuple 'ok req1 state)))

;; draft-ietf-httpapi-ratelimit-headers + RFC 6585 Retry-After
(defun ratelimit-headers (reset-secs)
  (map #"content-type"        #"application/problem+json"
       #"retry-after"         (integer_to_binary reset-secs)
       #"ratelimit-remaining" #"0"
       #"ratelimit-reset"     (integer_to_binary reset-secs)))

;; respond with a Problem Details error and record the OBS-004 rejection kind.
(defun reject (code slug reason kind req state)
  (cbcl-wire-obs:record_ingress_rejection kind)
  (respond-problem code slug reason req state))

(defun bind-idempotency (raw principal body)
  (if (=:= raw #"undefined")
    #"undefined"
    (cbcl-http-sig:idempotency-token raw principal (cbcl-http-sig:content-digest body))))

(defun claim-nonce (principal nonce)
  (if (=:= nonce 'undefined)
    'no-nonce
    (cbcl-nonce-store:claim (iolist_to_binary (list principal #":" nonce)))))

(defun authenticate-sig (req body)
  (cbcl-http-sig:authenticate-request
    (cowboy_req:method req)
    (cowboy_req:uri req)
    (cowboy_req:header #"signature-input"  req #"undefined")
    (cowboy_req:header #"signature"        req #"undefined")
    (cowboy_req:header #"content-digest"   req #"undefined")
    body
    (pubkey-fn)
    (erlang:system_time 'second)))

;; keyid -> enrolled Ed25519 public key (the authz registry); fail closed.
(defun pubkey-fn ()
  (lambda (keyid)
    (case (catch (cbcl-auth-shell-registry:lookup keyid))
      ((tuple 'ok entry) (tuple 'ok (maps:get 'public_key entry)))
      (_                 'error))))

(defun process-message (body principal req state)
  (case (cbcl-parser:parse-message body)
    ((tuple 'ok message)
     ;; REQ-006/CON-005/CON-006: a verified signature proves the producer's
     ;; IDENTITY; it must still be AUTHORIZED for the submitted dialect (and be
     ;; active). Identity ≠ authorization holds on the public door too.
     (case (authorize-producer principal message)
       ('ok
        (dispatch-or-fail message body principal req state))
       ((tuple 'error _why)
        (reject 403 #"forbidden" 'producer-not-authorized 'authz-reject req state))))
    ((tuple 'error reason)
     (reject 400 #"malformed-cbcl" reason 'malformed req state))))

;; A dialect ask requires capability for that dialect; other submissions (meta
;; substrate ops) require an enrolled, active principal.
(defun authorize-producer (principal message)
  (case (maps:get 'kind message 'unknown)
    ('dialect-message
     (cbcl-authz:authorize-id principal (maps:get 'dialect message)))
    (_
     (if (cbcl-authz:active? principal) 'ok (tuple 'error 'inactive)))))

(defun dispatch-or-fail (message body principal req state)
  (let* ((raw-idem (cowboy_req:header #"idempotency-key" req #"undefined"))
         ;; CON-005: bind the client's idempotency key to (keyid, content-digest)
         (idem     (bind-idempotency raw-idem principal body))
         (result   (cbcl-dispatcher:submit message body principal idem)))
    (case result
      ((tuple 'ok receipt-id seq capability dispatched-to)
       (respond-202 receipt-id seq capability dispatched-to req state))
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
      ;; CON-003: no capable authorized agent advertises the dialect.
      ((tuple 'error (tuple 'no-handler _dialect))
       (respond-problem 503 #"no-handler" 'no-handler req state))
      ((tuple 'error reason)
       (respond-problem 500 #"internal" reason req state)))))

;; --------------------------------------------------------------------
;; response helpers
;; --------------------------------------------------------------------

(defun respond-202 (receipt-id seq capability dispatched-to req state)
  (let ((body (jsx:encode (map #"receipt_id"     receipt-id
                               #"seq"            seq
                               #"status"         #"pending"
                               #"capability"     capability
                               #"dispatched_to"  dispatched-to))))
    (respond 202 body req state)))

(defun respond-problem (code type-slug reason req state)
  (let ((req1 (cowboy_req:reply
                code
                (map #"content-type" #"application/problem+json")
                (problem-body code type-slug reason)
                req)))
    (tuple 'ok req1 state)))

;; RFC 9457 Problem Details object (pure, testable): type/title/status/detail.
(defun problem-body (code type-slug reason)
  (jsx:encode
    (map #"type"   (iolist_to_binary (list #"https://cbcl.dev/problems/" type-slug))
         #"title"  type-slug
         #"status" code
         #"detail" (iolist_to_binary (io_lib:format "~p" (list reason))))))

(defun respond (code body req state)
  (let ((req1 (cowboy_req:reply
                code
                (map #"content-type" #"application/json")
                body
                req)))
    (tuple 'ok req1 state)))
