;;;; cbcl-authz: the routing-hub authorization decision (SPEC-012 REQ-002,
;;;; CON-006). Identity (a verified per-frame signature) is necessary but NOT
;;;; sufficient: authorization requires the claimed agent-id to be enrolled with
;;;; the SAME key, active, and granted the dialect. TOFU first-use grants none.
;;;;
;;;; decide/3 is pure (takes a registry lookup result). authorize/3 wires the
;;;; auth_shell enrolment registry and fails closed.

(defmodule cbcl-authz
  (export
    (decide 3)
    (authorize 3)
    (revoked? 2)
    (authorize-id 2)
    (active? 1)))

;; authorize-id(AgentId, Dialect) -> 'ok | {error, Reason}
;; Authorization when identity is ALREADY proven by other means (e.g. an HTTP
;; Message Signature verified against the enrolled key). Requires the identity to
;; be enrolled, active, and granted the dialect — no key-match (the caller proved
;; key possession). Unenrolled is refused (REQ-002: the public door grants
;; nothing to a key it has not enrolled). Reason :: unenrolled | revoked |
;; not-capable.
(defun authorize-id (agent-id dialect)
  (case (lookup agent-id)
    ((tuple 'error _) (tuple 'error 'unenrolled))
    ((tuple 'ok entry)
     (cond
       ((=/= (maps:get 'status entry 'undefined) 'active)
        (tuple 'error 'revoked))
       ((not (lists:member dialect (maps:get 'capabilities entry '())))
        (tuple 'error 'not-capable))
       ('true 'ok)))))

;; active?(AgentId) -> boolean — enrolled and active (no dialect capability
;; requirement; for non-dialect submissions like substrate meta ops).
(defun active? (agent-id)
  (case (lookup agent-id)
    ((tuple 'ok entry) (=:= (maps:get 'status entry 'undefined) 'active))
    ((tuple 'error _)  'false)))

;; decide(LookupResult, Pubkey, Dialect) -> 'ok | {error, Reason}
;;   LookupResult :: {ok, #{public_key, status, capabilities}} | {error, _}
;;   Reason :: unenrolled | revoked | key-mismatch | not-capable
(defun decide
  (((tuple 'error _) _pubkey _dialect)
   ;; not enrolled — a valid signature alone confers nothing (REQ-002)
   (tuple 'error 'unenrolled))
  (((tuple 'ok entry) pubkey dialect)
   (cond
     ((=/= (maps:get 'status entry 'undefined) 'active)
      (tuple 'error 'revoked))
     ;; the enrolled key must be the one that signed — binds identity to the grant
     ((=/= (maps:get 'public_key entry 'undefined) pubkey)
      (tuple 'error 'key-mismatch))
     ((not (lists:member dialect (maps:get 'capabilities entry '())))
      (tuple 'error 'not-capable))
     ('true 'ok))))

;; authorize(AgentId, Pubkey, Dialect) -> 'ok | {error, Reason}
;; Consult the enrolment registry and decide. Fails closed: if the registry is
;; unavailable or the lookup throws, the identity is treated as unenrolled.
(defun authorize (agent-id pubkey dialect)
  (decide (lookup agent-id) pubkey dialect))

(defun lookup (agent-id)
  (case (catch (cbcl-auth-shell-registry:lookup agent-id))
    ((tuple 'ok entry) (tuple 'ok entry))
    (_                 (tuple 'error 'not_found))))

;; revoked?(AgentId, Dialect) -> boolean — the dispatch-time authorization
;; re-check (CON-006). True iff an enrolment record EXISTS and the identity is
;; no longer authorized for the dialect (status not active, or the dialect was
;; removed from its grant). A missing record is NOT revoked: routing-registry
;; membership was already gated by authz at advertise (REQ-002/REQ-005); this
;; re-check exists to catch a grant revoked AFTER the agent connected.
(defun revoked? (agent-id dialect)
  (case (lookup agent-id)
    ((tuple 'ok entry)
     (orelse (=/= (maps:get 'status entry 'undefined) 'active)
             (not (lists:member dialect (maps:get 'capabilities entry '())))))
    ((tuple 'error _) 'false)))
