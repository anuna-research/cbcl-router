;;;; Effectful shell: capability enforcement for admin APIs (REQ-016, CON-006).
;;;;
;;;; require_admin(Token :: binary()) ->
;;;;   {ok, AgentId :: binary()}
;;;;   | {error, invalid_token | invalid_signature | expired | revoked}
;;;;   | {error, not_found}
;;;;   | {error, insufficient_capability}
;;;;
;;;; The check reads capabilities fresh from the registry on every call
;;;; (REQ-010a): a token whose subject has been downgraded or revoked since
;;;; issuance is rejected on the next call even if the token itself is still
;;;; cryptographically valid.

(defmodule cbcl-auth-shell-capability
  (export
    (require_admin 1)))

;;; -----------------------------------------------------------------------
;;; Public API
;;; -----------------------------------------------------------------------

(defun require_admin (token)
  (case (cbcl-auth-shell-session-token:verify token)
    ((tuple 'ok claims)
     (let ((agent-id (maps:get 'agent_id claims)))
       (check-admin-capability agent-id)))
    ((tuple 'error reason)
     (tuple 'error reason))))

;;; -----------------------------------------------------------------------
;;; Internals
;;; -----------------------------------------------------------------------

(defun check-admin-capability (agent-id)
  (case (cbcl-auth-shell-registry:lookup agent-id)
    ((tuple 'ok entry)
     (let ((capabilities (maps:get 'capabilities entry))
           (status       (maps:get 'status entry)))
       (cond
         ((not (=:= status 'active))
          (tuple 'error 'insufficient_capability))
         ((lists:member 'admin capabilities)
          (tuple 'ok agent-id))
         ('true
          (tuple 'error 'insufficient_capability)))))
    ((tuple 'error 'not_found)
     (tuple 'error 'not_found))))
