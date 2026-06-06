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
    (authorize 3)))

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
