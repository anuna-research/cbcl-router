;;;; Agent registry gen_server.
;;;;
;;;; Tracks the set of connected agents, which dialects each
;;;; advertises capability for, and an in-flight ask counter used by
;;;; the dispatcher's least-loaded selection (SPEC-001 REQ-008).
;;;;
;;;; SPEC-009 collapses the previous capability/dialect split: a
;;;; dialect IS a capability — being capable of performing the
;;;; workflow defined in that dialect. Routing matches on dialect
;;;; identity (the `<name>` in `(lang <name> (...))`), and an agent
;;;; advertising dialect X is assumed to handle every verb in X.
;;;; Subset advertisement is future work.
;;;;
;;;; Backed by ETS for concurrent reads from the dispatcher. The
;;;; in-flight counter uses ets:update_counter for lock-free updates
;;;; from the dispatcher's hot path.
;;;;
;;;; Process monitors: when an agent's WebSocket process dies, the
;;;; registry picks up the 'DOWN' message and drops that agent's
;;;; entries. This is the mechanism by which "an agent disconnecting"
;;;; becomes "don't route more work here" — no heartbeat timer
;;;; required for liveness (BEAM tells you when the process dies).
;;;;
;;;; ETS row shape:
;;;;   {agent-id, pid, principal, monitor-ref, dialects, inflight-count}

(defmodule cbcl-agent-registry
  (behaviour gen_server)
  (export
    (start_link 0)
    (register 4)
    (deregister 1)
    (select-agent 1)
    (incr-inflight 1)
    (decr-inflight 1)
    (inflight-count 1)
    (list-agents 0))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-agents)
(defun INFLIGHT-POS () 6)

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

;; Select an agent capable of the dialect using least-loaded policy:
;; among all agents advertising this dialect, pick the one with the
;; lowest in-flight count. First-fit on ties (ETS iteration order).
;; Returns {ok, AgentId, AgentPid} or {error, no-agent}.
(defun select-agent (dialect)
  (case (lists:filter
          (lambda (entry)
            (lists:member dialect (element 5 entry)))
          (ets:tab2list (TABLE)))
    (()                       (tuple 'error 'no-agent))
    ((cons head tail)
     (let ((winner (least-loaded head tail)))
       (tuple 'ok (element 1 winner) (element 2 winner))))))

;; Increment / decrement an agent's in-flight count. Both are
;; lock-free via ets:update_counter and silently no-op if the agent
;; has already been dropped (catch swallows badarg on missing row).
;; decr never goes below zero.
(defun incr-inflight (agent-id)
  (catch (ets:update_counter (TABLE) agent-id (tuple (INFLIGHT-POS) 1))))

(defun decr-inflight (agent-id)
  (catch (ets:update_counter (TABLE) agent-id
                              (tuple (INFLIGHT-POS) -1 0 0))))

;; Read-only count, for tests + dashboards.
(defun inflight-count (agent-id)
  (case (ets:lookup (TABLE) agent-id)
    (()           0)
    ((cons row _) (element (INFLIGHT-POS) row))))

(defun list-agents ()
  (gen_server:call 'cbcl-agent-registry 'list))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  ;; `public` is required: the dispatcher process calls
  ;; ets:update_counter directly on this table for lock-free
  ;; in-flight accounting (incr-inflight / decr-inflight). With
  ;; `protected` only the registry process could write, and the
  ;; counter updates would silently no-op (caught badarg).
  (ets:new (TABLE) (list 'set 'public 'named_table
                         (tuple 'keypos 1)
                         (tuple 'read_concurrency 'true)
                         (tuple 'write_concurrency 'true)))
  (tuple 'ok (map 'monitors (map))))

(defun handle_call
  (((tuple 'register agent-id pid principal dialects)
    _from state)
   (let ((ref (erlang:monitor 'process pid)))
     (ets:insert (TABLE)
       (tuple agent-id pid principal ref dialects 0))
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

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun drop-agent (agent-id _state)
  (ets:delete (TABLE) agent-id))

(defun least-loaded (head tail)
  (lists:foldl
    (lambda (entry best)
      (if (< (element (INFLIGHT-POS) entry)
             (element (INFLIGHT-POS) best))
        entry
        best))
    head
    tail))
