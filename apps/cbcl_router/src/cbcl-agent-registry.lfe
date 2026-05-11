;;;; Agent registry gen_server.
;;;;
;;;; Tracks the set of connected agents and which dialects each
;;;; advertises capability for. SPEC-009 collapses the previous
;;;; capability/dialect split: a dialect IS a capability — being
;;;; capable of performing the workflow defined in that dialect.
;;;; Routing therefore matches on dialect identity (the `<name>` in
;;;; `(lang <name> (...))`), and an agent advertising dialect X is
;;;; assumed to handle every verb in X. Subset advertisement is
;;;; future work.
;;;;
;;;; Backed by ETS for concurrent reads from the dispatcher.
;;;;
;;;; Process monitors: when an agent's WebSocket process dies, the
;;;; registry picks up the 'DOWN' message and drops that agent's
;;;; entries. This is the mechanism by which "an agent disconnecting"
;;;; becomes "don't route more work here" — no heartbeat timer
;;;; required for liveness (BEAM tells you when the process dies).

(defmodule cbcl-agent-registry
  (behaviour gen_server)
  (export
    (start_link 0)
    (register 4)
    (deregister 1)
    (select-agent 1)
    (list-agents 0))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-agents)

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-agent-registry) (MODULE) '() '()))

(defun register (agent-id pid principal dialects)
  (gen_server:call 'cbcl-agent-registry
    (tuple 'register agent-id pid principal dialects)))

(defun deregister (agent-id)
  (gen_server:cast 'cbcl-agent-registry (tuple 'deregister agent-id)))

;; Return {ok, AgentId, AgentPid} for an agent advertising the
;; dialect, or {error, no-agent} if none available.
;; Current policy: first-fit. TODO: least-loaded + round-robin per
;; SPEC-001 REQ-008.
(defun select-agent (dialect)
  (case (lists:filter
          (lambda (entry)
            (lists:member dialect (element 5 entry)))
          (ets:tab2list (TABLE)))
    (()                       (tuple 'error 'no-agent))
    ((cons entry _rest)       (tuple 'ok
                                     (element 1 entry)
                                     (element 2 entry)))))

(defun list-agents ()
  (gen_server:call 'cbcl-agent-registry 'list))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  (ets:new (TABLE) (list 'set 'protected 'named_table
                         (tuple 'keypos 1)
                         (tuple 'read_concurrency 'true)))
  (tuple 'ok (map 'monitors (map))))

(defun handle_call
  (((tuple 'register agent-id pid principal dialects)
    _from state)
   (let ((ref (erlang:monitor 'process pid)))
     (ets:insert (TABLE)
       (tuple agent-id pid principal ref dialects))
     (tuple 'reply 'ok
            (maps:update_with 'monitors
              (lambda (m) (maps:put ref agent-id m))
              state))))
  (('list _from state)
   (tuple 'reply (ets:tab2list (TABLE)) state))
  ((_ _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

(defun handle_cast
  (((tuple 'deregister agent-id) state)
   (drop-agent agent-id state)
   (tuple 'noreply state))
  ((_ state)
   (tuple 'noreply state)))

(defun handle_info
  (((tuple 'DOWN ref 'process _pid _reason) state)
   (let ((monitors (maps:get 'monitors state (map))))
     (case (maps:find ref monitors)
       ((tuple 'ok agent-id)
        (drop-agent agent-id state)
        (tuple 'noreply
               (maps:update 'monitors (maps:remove ref monitors) state)))
       ('error
        (tuple 'noreply state)))))
  ((_ state)
   (tuple 'noreply state)))

(defun terminate (_reason _state) 'ok)
(defun code_change (_old state _extra) (tuple 'ok state))

(defun drop-agent (agent-id _state)
  (ets:delete (TABLE) agent-id))
