;;;; Effectful shell: Cowboy 2.x HTTP handler for auth challenge endpoints
;;;; (CON-006; REQ-008, REQ-009, REQ-016).
;;;;
;;;;   GET  /auth/v1/challenge?agent_id=...   →  issue a fresh challenge
;;;;   POST /auth/v1/verify                   →  verify signature, return JWT
;;;;   GET  /auth/v1/router-pubkey            →  hex(router public key)
;;;;
;;;; The /auth/v1/enroll/initiate WebSocket upgrade is in
;;;; cbcl-auth-shell-ws-handler (separate behaviour).
;;;;
;;;; Pre-condition ordering for /verify is enforced *exactly* in the order
;;;; the spec specifies: consume → registry lookup → signature verify → JWT.
;;;; The POST-body agent_id MUST NOT override the agent_id bound to the
;;;; challenge record (REQ-016 anti-substitution).

(defmodule cbcl-auth-shell-http-handler
  (export
    (init 2)
    (terminate 3)))

;;; -------------------------------------------------------------------------
;;; init/2 — Cowboy entry point. Dispatches by path + method, replies, and
;;; returns {ok, Req, _} which tells Cowboy the handler is done.
;;; -------------------------------------------------------------------------

(defun init (req state)
  (let* ((path   (cowboy_req:path req))
         (method (cowboy_req:method req))
         (req2   (dispatch path method req)))
    (tuple 'ok req2 state)))

(defun terminate (_reason _req _state) 'ok)

(defun dispatch (path method req)
  (case (tuple path method)
    (`#(#"/auth/v1/challenge" #"GET")     (handle-challenge req))
    (`#(#"/auth/v1/verify"    #"POST")    (handle-verify req))
    (`#(#"/auth/v1/router-pubkey" #"GET") (handle-router-pubkey req))
    (_ (reply-json req 404 (map 'error #"NOT_FOUND")))))

;;; -------------------------------------------------------------------------
;;; GET /auth/v1/challenge
;;; -------------------------------------------------------------------------

(defun handle-challenge (req)
  (let* ((qs       (cowboy_req:parse_qs req))
         (agent-id (proplists:get_value #"agent_id" qs)))
    (case agent-id
      ('undefined
        (reply-json req 400 (map 'error #"MISSING_AGENT_ID")))
      (_
        (case (cbcl-auth-shell-challenge-store:issue agent-id)
          ((tuple 'ok challenge)
            (let ((id     (maps:get 'challenge_id  challenge))
                  (nonce  (maps:get 'nonce         challenge))
                  ;; Internal store uses ms; HTTP API exposes Unix seconds
                  ;; for parity with iat/exp in the JWT (RFC 7519).
                  (exp-ms (maps:get 'expires_at_ms challenge 0)))
              (reply-json req 200
                (map 'challenge_id (b64url id)
                     'nonce        (hex nonce)
                     'expires_at   (div exp-ms 1000)))))
          ((tuple 'error reason)
            (reply-json req 500
              (map 'error  #"CHALLENGE_ISSUE_FAILED"
                   'reason (atom-to-bin reason)))))))))

;;; -------------------------------------------------------------------------
;;; POST /auth/v1/verify
;;;
;;; Order of operations (matches the spec exactly):
;;;   1. Decode JSON body and parse fields.
;;;   2. consume(challenge_id) — this is the authoritative source of the
;;;      agent_id and nonce; the body's agent_id is informational only.
;;;   3. registry:lookup(bound_agent_id) — confirm the agent is enrolled
;;;      and not revoked (REQ-010a).
;;;   4. Build the canonical challenge bytes from (nonce, ts, agent_id)
;;;      and verify the Ed25519 signature with the registered public key.
;;;   5. Issue a JWT bound to bound_agent_id.
;;; -------------------------------------------------------------------------

(defun handle-verify (req)
  (case (read-json-body req)
    ((tuple 'error err req2)
      (reply-json req2 400 (map 'error err)))
    ((tuple 'ok body req2)
      (let ((cid-b64 (maps:get #"challenge_id" body 'undefined))
            (sig-b64 (maps:get #"signature"    body 'undefined))
            (ts      (maps:get #"timestamp"    body 'undefined)))
        (cond
          ((or (=:= cid-b64 'undefined)
               (=:= sig-b64 'undefined)
               (=:= ts      'undefined))
            (reply-json req2 400 (map 'error #"MISSING_FIELDS")))
          ;; Timestamp must be a non-negative 64-bit unsigned integer.
          ;; cbcl-crypto-challenge:build/3 packs it into a 64-bit big-
          ;; endian field and would crash with badarg on a non-integer
          ;; value. Reject in field-parsing so a malformed request 400s
          ;; instead of consuming the challenge nonce.
          ((not (valid-timestamp? ts))
            (reply-json req2 400 (map 'error #"BAD_TIMESTAMP")))
          ;; Freshness window per REQ-009 / ADR-006: |ts - router_clock|
          ;; must be ≤ 30s. Defends against replay across long delays
          ;; and far-future signatures forged before clock-skew correction.
          ((stale-timestamp? ts)
            (reply-json req2 401 (map 'error #"TIMESTAMP_STALE")))
          ('true
            (verify-step-2-consume req2 cid-b64 sig-b64 ts)))))))

(defun verify-skew-seconds () 30)

(defun valid-timestamp? (ts)
  (and (is_integer ts)
       (>= ts 0)
       (=< ts 18446744073709551615)))    ; 2^64 - 1

(defun stale-timestamp? (ts)
  (let ((now (cbcl-auth-shell-clock:now-unix)))
    (> (abs (- now ts)) (verify-skew-seconds))))

(defun verify-step-2-consume (req cid-b64 sig-b64 ts)
  (case (b64url-decode cid-b64)
    ((tuple 'error _) (reply-json req 400 (map 'error #"BAD_CHALLENGE_ID")))
    ((tuple 'ok cid)
      (case (cbcl-auth-shell-challenge-store:consume cid)
        ((tuple 'error 'not_found)
          (reply-json req 404 (map 'error #"CHALLENGE_NOT_FOUND")))
        ((tuple 'error 'challenge_expired)
          (reply-json req 410 (map 'error #"CHALLENGE_EXPIRED")))
        ((tuple 'error 'challenge_consumed)
          (reply-json req 409 (map 'error #"CHALLENGE_CONSUMED")))
        ((tuple 'ok challenge)
          (verify-step-3-lookup req challenge sig-b64 ts))))))

(defun verify-step-3-lookup (req challenge sig-b64 ts)
  (let ((bound-id (maps:get 'agent_id challenge))
        (nonce    (maps:get 'nonce    challenge)))
    (case (cbcl-auth-shell-registry:lookup bound-id)
      ((tuple 'error 'not_found)
        (reply-json req 404 (map 'error #"AGENT_NOT_REGISTERED")))
      ((tuple 'ok rec)
        (case (maps:get 'status rec 'active)
          ('revoked
            (reply-json req 403 (map 'error #"AGENT_REVOKED")))
          (_
            (verify-step-4-signature req bound-id nonce ts sig-b64
                                     (maps:get 'public_key rec))))))))

(defun verify-step-4-signature (req bound-id nonce ts sig-b64 pk)
  ;; Per CON-006 / SPEC-007 §1140 the auth signature is base64-encoded
  ;; (64 bytes Ed25519 → 88-char b64 with padding, or 86-char b64url).
  ;; Accept both standard and url-safe variants.
  (case (decode-sig sig-b64)
    ((tuple 'error _) (reply-json req 400 (map 'error #"BAD_SIGNATURE")))
    ((tuple 'ok sig)
      (cond
        ((not (=:= (byte_size sig) 64))
          (reply-json req 400 (map 'error #"BAD_SIGNATURE_LENGTH")))
        ('true
          (let ((msg (cbcl-crypto-challenge:build nonce ts bound-id)))
            (case (cbcl-crypto-ed25519:verify pk msg sig)
              ('false (reply-json req 401 (map 'error #"SIGNATURE_INVALID")))
              ('true  (verify-step-5-issue-jwt req bound-id)))))))))

(defun decode-sig (b)
  ;; Try url-safe first (no padding) then fall back to standard base64.
  (case (catch (base64:decode b (map 'mode 'urlsafe 'padding 'false)))
    (`#('EXIT ,_)
      (case (catch (base64:decode b))
        (`#('EXIT ,_) (tuple 'error 'bad_base64))
        (decoded      (tuple 'ok decoded))))
    (decoded (tuple 'ok decoded))))

(defun verify-step-5-issue-jwt (req bound-id)
  ;; session-token:issue returns {ok, #{token => Bin, expires_at_ms => Ms}}.
  ;; Unwrap so the JSON body has the bearer string at the top level —
  ;; clients use `token` as the Authorization value, not a nested map.
  (case (cbcl-auth-shell-session-token:issue bound-id)
    ((tuple 'ok token-map)
      (let ((token  (maps:get 'token         token-map))
            (exp-ms (maps:get 'expires_at_ms token-map 0)))
        (reply-json req 200
          (map 'token       token
               'agent_id    bound-id
               'expires_at  (div exp-ms 1000)))))
    ((tuple 'error reason)
      (reply-json req 500
        (map 'error  #"TOKEN_ISSUE_FAILED"
             'reason (atom-to-bin reason))))))

;;; -------------------------------------------------------------------------
;;; GET /auth/v1/router-pubkey
;;; -------------------------------------------------------------------------

(defun handle-router-pubkey (req)
  (let ((pk (cbcl-auth-shell-router-keypair:public-key)))
    (reply-json req 200
      (map 'router_public_key (hex pk)
           'algorithm          #"ed25519"))))

;;; -------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------

(defun reply-json (req status body)
  (cowboy_req:reply
    status
    (map #"content-type" #"application/json")
    (jsx:encode body)
    req))

(defun read-json-body (req)
  (case (catch (cowboy_req:read_body req))
    (`#(ok ,bytes ,req2)
      (case (catch (jsx:decode bytes (list 'return_maps)))
        (`#('EXIT ,_) (tuple 'error #"BAD_JSON" req2))
        (parsed       (tuple 'ok parsed req2))))
    (other (tuple 'error #"BODY_READ_FAILED" req))))

(defun hex (bytes)
  (erlang:iolist_to_binary
    (lists:map (lambda (b) (io_lib:format "~2.16.0b" (list b)))
               (binary_to_list bytes))))

(defun hex-decode (hex-bin)
  (case (catch
          (let* ((s     (erlang:binary_to_list hex-bin))
                 (pairs (chunk-pairs s)))
            (erlang:list_to_binary
              (lists:map (lambda (p) (erlang:list_to_integer p 16)) pairs))))
    (`#('EXIT ,_) (tuple 'error 'bad_hex))
    (b            (tuple 'ok b))))

(defun chunk-pairs (l)
  (case l
    (()                       ())
    ((cons a (cons b rest))   (cons (list a b) (chunk-pairs rest)))
    (_                        (error 'odd_length))))

(defun b64url (bytes)
  (base64:encode bytes (map 'mode 'urlsafe 'padding 'false)))

(defun b64url-decode (b)
  (case (catch (base64:decode b (map 'mode 'urlsafe 'padding 'false)))
    (`#('EXIT ,_) (tuple 'error 'bad_base64))
    (decoded      (tuple 'ok decoded))))

(defun atom-to-bin (a)
  (case a
    (atom (when (is_atom atom)) (erlang:atom_to_binary atom 'utf8))
    (_ (erlang:term_to_binary a))))
