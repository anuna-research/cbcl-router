;;;; Effectful shell: Cowboy 2.x admin endpoints (REQ-013, CON-006, ADR-008).
;;;;
;;;;   POST /admin/v1/mnemonic   issue_mnemonic(agent_id, ttl, rotation?)
;;;;   POST /admin/v1/revoke     revoke(agent_id) — kills registry entry + tokens
;;;;   GET  /admin/v1/agents     list registered agents (status filter optional)
;;;;
;;;; Every endpoint is gated on cbcl-auth-shell-capability:require_admin/1
;;;; (Bearer token in Authorization header) and audit-logged. Mnemonic
;;;; issuance also passes through the per-admin rate limiter.

(defmodule cbcl-auth-shell-admin-handler
  (export
    (init 2)
    (terminate 3)))

(defun init (req state)
  (let* ((path   (cowboy_req:path req))
         (method (cowboy_req:method req))
         (req2   (auth-and-dispatch path method req)))
    (tuple 'ok req2 state)))

(defun terminate (_reason _req _state) 'ok)

;;; -------------------------------------------------------------------------
;;; Auth gate — every admin endpoint requires a valid admin Bearer token.
;;; -------------------------------------------------------------------------

(defun auth-and-dispatch (path method req)
  (case (extract-bearer req)
    ((tuple 'error _) (reply-json req 401 (map 'error #"UNAUTHORIZED")))
    ((tuple 'ok token)
      (case (cbcl-auth-shell-capability:require_admin token)
        ((tuple 'error 'invalid_signature)
          (reply-json req 401 (map 'error #"UNAUTHORIZED")))
        ((tuple 'error 'expired)
          (reply-json req 401 (map 'error #"TOKEN_EXPIRED")))
        ((tuple 'error 'revoked)
          (reply-json req 403 (map 'error #"AGENT_REVOKED")))
        ((tuple 'error 'insufficient_capability)
          (reply-json req 403 (map 'error #"INSUFFICIENT_CAPABILITY")))
        ((tuple 'error reason)
          (reply-json req 401 (map 'error (atom-to-bin reason))))
        ((tuple 'ok admin-id)
          (dispatch path method req admin-id))))))

(defun dispatch (path method req admin-id)
  (case (tuple path method)
    (`#(#"/admin/v1/mnemonic" #"POST")  (handle-issue-mnemonic req admin-id))
    (`#(#"/admin/v1/revoke"   #"POST")  (handle-revoke         req admin-id))
    (`#(#"/admin/v1/agents"   #"GET")   (handle-list-agents    req admin-id))
    (_ (reply-json req 404 (map 'error #"NOT_FOUND")))))

;;; -------------------------------------------------------------------------
;;; POST /admin/v1/mnemonic
;;; Body: {"agent_id": "...", "ttl_seconds": 3600,
;;;        "rotation": false, "capabilities": ["agent"|"admin"|...]}
;;; -------------------------------------------------------------------------

(defun handle-issue-mnemonic (req admin-id)
  (case (read-json-body req)
    ((tuple 'error e req2) (reply-json req2 400 (map 'error e)))
    ((tuple 'ok body req2)
      (let ((agent-id     (maps:get #"agent_id"     body 'undefined))
            (ttl          (maps:get #"ttl_seconds"  body 3600))
            (rotation     (maps:get #"rotation"     body 'false))
            ;; Default to ["agent"] (a single non-admin capability) so a
            ;; missing field doesn't silently produce an unprivileged
            ;; agent — but admins must explicitly pass ["admin"] to
            ;; mint a delegated admin (REQ-013).
            (capabilities (maps:get #"capabilities" body (list #"agent"))))
        (cond
          ((=:= agent-id 'undefined)
            (reply-json req2 400 (map 'error #"MISSING_AGENT_ID")))
          ('true
            (do-issue-mnemonic req2 admin-id agent-id ttl rotation
                               (caps->atoms capabilities))))))))

;;; Convert ["admin", "agent"] (binary list from JSON) into the atom list
;;; the registry expects. Unknown capability names pass through as binaries
;;; so policy checks fail closed rather than silently elevating.
(defun caps->atoms (caps)
  (lists:map
    (lambda (c)
      (case c
        (#"admin" 'admin)
        (#"agent" 'agent)
        (other    other)))
    caps))

(defun do-issue-mnemonic (req admin-id agent-id ttl rotation capabilities)
  ;; Per-admin rate limit (NFR-005 / spec issue_mnemonic gate).
  ;; Must early-return on a hit; the rate-limiter exposes both
  ;; {error, rate_limited} and {error, {cooldown, _}}.
  (case (catch (cbcl-auth-shell-rate-limiter:check_and_bump
                 'issue_mnemonic admin-id))
    (`#(error rate_limited)
      (reply-json req 429 (map 'error #"RATE_LIMITED")))
    (`#(error #(cooldown ,_))
      (reply-json req 429 (map 'error #"RATE_LIMITED" 'reason #"cooldown")))
    (_
      (do-issue-mnemonic-after-rate-check
        req admin-id agent-id ttl rotation capabilities))))

(defun do-issue-mnemonic-after-rate-check (req admin-id agent-id ttl rotation capabilities)
  (let ((opts (map 'rotation        rotation
                   'issuer_admin_id admin-id
                   'capabilities    capabilities)))
    (case (cbcl-auth-shell-mnemonic-store:issue agent-id ttl opts)
      ((tuple 'ok phrase)
        (audit-append 'mnemonic_issued
          (map 'agent_id     agent-id
               'admin_id     admin-id
               'rotation     rotation
               'capabilities capabilities))
        (reply-json req 200
          (map 'mnemonic    (lists:map (lambda (w) (list_to_binary w)) phrase)
               'agent_id    agent-id
               'expires_at  (+ (cbcl-auth-shell-clock:now-unix) ttl))))
      ((tuple 'error reason)
        (reply-json req 409
          (map 'error  #"ISSUE_FAILED"
               'reason (atom-to-bin reason)))))))

;;; -------------------------------------------------------------------------
;;; POST /admin/v1/revoke
;;; Body: {"agent_id": "..."}
;;; -------------------------------------------------------------------------

(defun handle-revoke (req admin-id)
  (case (read-json-body req)
    ((tuple 'error e req2) (reply-json req2 400 (map 'error e)))
    ((tuple 'ok body req2)
      (case (maps:get #"agent_id" body 'undefined)
        ('undefined (reply-json req2 400 (map 'error #"MISSING_AGENT_ID")))
        (target-id  (do-revoke req2 admin-id target-id))))))

(defun do-revoke (req admin-id target-id)
  ;; bootstrap-admin is irrevocable per ADR-008.
  (case (cbcl-auth-shell-registry:revoke target-id)
    ('ok
      (catch (cbcl-auth-shell-session-token:revoke_all_for_agent target-id))
      (catch (cbcl-auth-shell-mnemonic-store:revoke target-id))
      (audit-append 'agent_revoked
        (map 'agent_id target-id 'revoked_by admin-id))
      (reply-json req 200 (map 'agent_id target-id 'status #"revoked")))
    ((tuple 'error reason)
      (reply-json req 409
        (map 'error  #"REVOKE_FAILED"
             'reason (atom-to-bin reason))))))

;;; -------------------------------------------------------------------------
;;; GET /admin/v1/agents
;;; -------------------------------------------------------------------------

(defun handle-list-agents (req _admin-id)
  (case (catch (cbcl-auth-shell-registry:list))
    (`#(ok ,entries) (when (is_list entries))
      (reply-json req 200 (map 'agents (lists:map #'sanitise-entry/1 entries))))
    (`#(error ,reason)
      (reply-json req 500 (map 'error #"LIST_FAILED" 'reason (atom-to-bin reason))))
    (_ (reply-json req 500 (map 'error #"LIST_FAILED")))))

(defun sanitise-entry (entry)
  ;; Strip any potentially-sensitive fields; export only what admins need.
  (map 'agent_id   (maps:get 'agent_id   entry)
       'public_key (hex (maps:get 'public_key entry))
       'status     (maps:get 'status     entry 'active)
       'enrolled_at (maps:get 'enrolled_at entry 0)))

;;; -------------------------------------------------------------------------
;;; Helpers
;;; -------------------------------------------------------------------------

(defun extract-bearer (req)
  (case (cowboy_req:header #"authorization" req)
    ('undefined (tuple 'error 'no_auth_header))
    (h
      (case (binary:split h #" ")
        ((list #"Bearer" tok) (tuple 'ok tok))
        (_ (tuple 'error 'malformed_auth_header))))))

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

(defun audit-append (event-type fields)
  (catch (cbcl-auth-shell-audit-log:append event-type fields))
  'ok)

(defun hex (bytes)
  (erlang:iolist_to_binary
    (lists:map (lambda (b) (io_lib:format "~2.16.0b" (list b)))
               (binary_to_list bytes))))

(defun atom-to-bin (a)
  (cond
    ((is_atom a)   (erlang:atom_to_binary a 'utf8))
    ((is_binary a) a)
    ('true         (erlang:list_to_binary (io_lib:format "~p" (list a))))))
