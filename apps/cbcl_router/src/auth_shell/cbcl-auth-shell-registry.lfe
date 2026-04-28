;;;; Effectful shell: agent public-key registry (CON-004; REQ-007, REQ-010,
;;;;                  REQ-011, REQ-012).
;;;;
;;;; Mnesia table cbcl_agent_registry, keyed by agent_id:
;;;;   {cbcl_agent_registry, agent_id, public_key, enrolled_at,
;;;;                         status, capabilities, enrolled_by}
;;;; ETS table cbcl_agent_registry_cache mirrors Mnesia for sub-millisecond
;;;; lookups (NFR-003); entries are evicted immediately on revocation (NFR-008).
;;;;
;;;; register(AgentId, PublicKey, Metadata) -> {ok, enrolled} | {error, Reason}
;;;; lookup(AgentId)                        -> {ok, Entry} | {error, not_found}
;;;; revoke(AgentId)                        -> ok | {error, Reason}
;;;; list()                                 -> {ok, [Entry]}

(defmodule cbcl-auth-shell-registry
  (behaviour gen_server)
  (export
    (start_link 0)
    (register 3)
    (lookup 1)
    (revoke 1)
    (list 0)
    (flush 0)
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

;;; -----------------------------------------------------------------------
;;; Public API
;;; -----------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link
    (tuple 'local 'cbcl-auth-shell-registry)
    (MODULE) '() '()))

(defun register (agent-id public-key metadata)
  (gen_server:call 'cbcl-auth-shell-registry
                   (tuple 'register agent-id public-key metadata)))

;;; lookup/1 reads directly from the ETS cache (sub-millisecond, NFR-003);
;;; falls back to Mnesia on a cache miss and repopulates the cache entry.
(defun lookup (agent-id)
  (case (ets:lookup 'cbcl_agent_registry_cache agent-id)
    ((list (tuple _ entry)) (tuple 'ok entry))
    ('()
     (case (mnesia:dirty_read 'cbcl_agent_registry agent-id)
       ((list rec)
        (let ((entry (rec-to-map rec)))
          (ets:insert 'cbcl_agent_registry_cache (tuple agent-id entry))
          (tuple 'ok entry)))
       ('()
        (tuple 'error 'not_found))))))

(defun revoke (agent-id)
  (gen_server:call 'cbcl-auth-shell-registry
                   (tuple 'revoke agent-id)))

(defun list ()
  (gen_server:call 'cbcl-auth-shell-registry 'list))

;;; flush/0 — test helper: removes all entries from both stores
(defun flush ()
  (gen_server:call 'cbcl-auth-shell-registry 'flush))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (mnesia:start)
  (ensure-table)
  (ets:new 'cbcl_agent_registry_cache '(named_table set public))
  (populate-cache)
  (tuple 'ok (map)))

(defun handle_call (req _from state)
  (case req
    ((tuple 'register agent-id public-key metadata)
     (tuple 'reply (do-register agent-id public-key metadata) state))
    ((tuple 'revoke agent-id)
     (tuple 'reply (do-revoke agent-id) state))
    ('list
     (let ((recs (mnesia:dirty_match_object
                   (tuple 'cbcl_agent_registry '_ '_ '_ '_ '_ '_))))
       (tuple 'reply
              (tuple 'ok (lists:map (lambda (r) (rec-to-map r)) recs))
              state)))
    ('flush
     (ets:delete_all_objects 'cbcl_agent_registry_cache)
     (mnesia:clear_table 'cbcl_agent_registry)
     (tuple 'reply 'ok state))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (_info state)
  (tuple 'noreply state))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Internals
;;; -----------------------------------------------------------------------

(defun ensure-table ()
  ;; disc_copies so registered agents survive router restarts. Without
  ;; this, every non-bootstrap agent disappears on restart and starts
  ;; getting AGENT_NOT_REGISTERED at /auth/v1/verify until they re-enroll.
  (cbcl-auth-shell-mnesia:ensure-disc-table
    'cbcl_agent_registry
    '(agent_id public_key enrolled_at status capabilities enrolled_by)))

(defun populate-cache ()
  (lists:foreach
    (lambda (rec)
      (ets:insert 'cbcl_agent_registry_cache
                  (tuple (element 2 rec) (rec-to-map rec))))
    (mnesia:dirty_match_object
      (tuple 'cbcl_agent_registry '_ '_ '_ '_ '_ '_))))

(defun rec-to-map (rec)
  (map 'agent_id     (element 2 rec)
       'public_key   (element 3 rec)
       'enrolled_at  (element 4 rec)
       'status       (element 5 rec)
       'capabilities (element 6 rec)
       'enrolled_by  (element 7 rec)))

(defun do-register (agent-id public-key metadata)
  (let* ((rotation     (maps:get 'rotation metadata 'false))
         (capabilities (maps:get 'capabilities metadata '()))
         (enrolled-by  (maps:get 'enrolled_by metadata 'undefined))
         (enrolled-at  (cbcl-auth-shell-clock:now-unix))
         (result
           (mnesia:transaction
             (lambda ()
               (case (mnesia:read 'cbcl_agent_registry agent-id)
                 ((list (tuple 'cbcl_agent_registry _ _ _ 'active _ _))
                  (if (not (=:= rotation 'true))
                    (mnesia:abort 'already_registered)
                    (progn
                      (mnesia:write
                        (tuple 'cbcl_agent_registry
                               agent-id public-key enrolled-at
                               'active capabilities enrolled-by))
                      (tuple 'ok 'enrolled))))
                 (_
                  (mnesia:write
                    (tuple 'cbcl_agent_registry
                           agent-id public-key enrolled-at
                           'active capabilities enrolled-by))
                  (tuple 'ok 'enrolled)))))))
    (case result
      ((tuple 'atomic (tuple 'ok 'enrolled))
       (let ((entry (map 'agent_id     agent-id
                         'public_key   public-key
                         'enrolled_at  enrolled-at
                         'status       'active
                         'capabilities capabilities
                         'enrolled_by  enrolled-by)))
         (ets:insert 'cbcl_agent_registry_cache (tuple agent-id entry))
         (do-audit 'register (map 'agent_id agent-id 'status 'active))
         (tuple 'ok 'enrolled)))
      ((tuple 'aborted 'already_registered)
       (tuple 'error 'already_registered))
      ((tuple 'aborted reason)
       (tuple 'error reason)))))

(defun do-revoke (agent-id)
  ;; The bootstrap-admin entry is managed exclusively via the env var +
  ;; restart (ADR-008, REQ-013).  Runtime revocation is blocked to prevent
  ;; accidental or malicious lock-out.
  (if (=:= agent-id #"bootstrap-admin")
    (progn
      (do-audit 'bootstrap_admin_revoke_rejected (map 'agent_id agent-id))
      (tuple 'error 'BOOTSTRAP_ADMIN_IRREVOCABLE))
    (let ((result
            (mnesia:transaction
              (lambda ()
                (case (mnesia:read 'cbcl_agent_registry agent-id)
                  ((list (tuple 'cbcl_agent_registry _ pk ea _ caps eb))
                   (mnesia:write
                     (tuple 'cbcl_agent_registry agent-id pk ea 'revoked caps eb))
                   'ok)
                  ('()
                   (mnesia:abort 'not_found)))))))
      (case result
        ((tuple 'atomic 'ok)
         ;; Invalidate cache immediately (NFR-008: within 1 second).
         (ets:delete 'cbcl_agent_registry_cache agent-id)
         (do-audit 'revoke (map 'agent_id agent-id))
         'ok)
        ((tuple 'aborted 'not_found)
         (tuple 'error 'not_found))
        ((tuple 'aborted reason)
         (tuple 'error reason))))))

;;; Best-effort audit: the audit-log module is called before returning from
;;; every mutation. Failures are swallowed so the registry remains usable
;;; while the audit-log implementation is pending.
(defun do-audit (event-type payload)
  (try
    (cbcl-auth-shell-audit-log:append event-type payload)
  (catch
    ((tuple _ _ _) 'ok))))
