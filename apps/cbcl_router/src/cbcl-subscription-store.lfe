;;;; Subscription store for SPEC-009 slice 2.
;;;;
;;;; Tracks which connected agents want to be taught newly-registered
;;;; dialects, and which name pattern they care about. Subscriptions
;;;; are tied to the agent's WebSocket pid; a monitor cleans up the
;;;; entry automatically when the agent disconnects (no liveness
;;;; timer required, BEAM tells us when the process dies).
;;;;
;;;; Subscription = forward-looking capability declaration. An agent
;;;; saying "subscribe to (speak? arena-*)" is saying "I'd like to
;;;; become capable of any arena-* dialect that gets taught to this
;;;; router". The router answers by pushing the teach frame; the
;;;; agent then installs whatever skills the define implies and
;;;; re-registers its dialects list.
;;;;
;;;; Pattern grammar (slice 2 minimum):
;;;;   * — match anything
;;;;   <name> — exact match
;;;;   <prefix>* — prefix match
;;;;
;;;; Table shape: {agent-id, pid, pattern, monitor-ref, subscribed-at}

(defmodule cbcl-subscription-store
  (behaviour gen_server)
  (export
    (start_link 0)
    (subscribe 3)
    (unsubscribe 2)
    (matching 1)
    (list-all 0))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-subscriptions)

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link
    (tuple 'local 'cbcl-subscription-store) (MODULE) '() '()))

;; Register a subscription. Re-subscribing the same agent-id replaces
;; the previous pattern (latest-write-wins per agent).
(defun subscribe (agent-id pid pattern)
  (gen_server:call 'cbcl-subscription-store
    (tuple 'subscribe agent-id pid pattern)))

;; Drop the subscription for an agent-id explicitly, but only when the
;; caller owns the currently registered WebSocket pid. Returns
;; {error, stale-pid} for a mismatched pid so direct callers can detect
;; reconnect races. Auto-cleanup on process death also works via monitor.
(defun unsubscribe (agent-id pid)
  (gen_server:call 'cbcl-subscription-store
    (tuple 'unsubscribe agent-id pid)))

;; Return [{agent-id, pid}, ...] for subscribers whose pattern matches
;; the given dialect name.
(defun matching (dialect-name)
  (lists:filtermap
    (lambda (row)
      (let ((agent-id (element 1 row))
            (pid      (element 2 row))
            (pattern  (element 3 row)))
        (case (pattern-matches? pattern dialect-name)
          ('true  (tuple 'true (tuple agent-id pid)))
          ('false 'false))))
    (ets:tab2list (TABLE))))

(defun list-all ()
  (ets:tab2list (TABLE)))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  (ets:new (TABLE)
    (list 'set 'protected 'named_table
          (tuple 'keypos 1)
          (tuple 'read_concurrency 'true)))
  (tuple 'ok (map 'monitors (map))))

(defun handle_call
  (((tuple 'subscribe agent-id pid pattern) _from state)
   ;; Drop any prior entry for the same agent-id first (and its monitor).
   (let* ((state1   (drop-monitor-for agent-id state))
          (ref      (erlang:monitor 'process pid))
          (now      (erlang:system_time 'microsecond))
          (monitors (maps:get 'monitors state1 (map)))
          (state2   (maps:put 'monitors (maps:put ref agent-id monitors) state1)))
     (ets:insert (TABLE) (tuple agent-id pid pattern ref now))
     (tuple 'reply 'ok state2)))
  (((tuple 'unsubscribe agent-id pid) _from state)
   (case (ets:lookup (TABLE) agent-id)
     (() (tuple 'reply 'ok state))
     ((cons row _)
      (case (=:= (element 2 row) pid)
        ('true
         (let ((state1 (drop-monitor-for agent-id state)))
           (ets:delete (TABLE) agent-id)
           (tuple 'reply 'ok state1)))
        ('false
         (tuple 'reply (tuple 'error 'stale-pid) state))))))
  ((_request _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

(defun handle_cast
  ((_msg state)
   (tuple 'noreply state)))

(defun handle_info
  (((tuple 'DOWN ref 'process _pid _reason) state)
   (let ((monitors (maps:get 'monitors state (map))))
     (case (maps:find ref monitors)
       ((tuple 'ok agent-id)
        (ets:delete (TABLE) agent-id)
        (tuple 'noreply
               (maps:put 'monitors (maps:remove ref monitors) state)))
       ('error
        (tuple 'noreply state)))))
  ((_info state)
   (tuple 'noreply state)))

(defun terminate (_reason _state) 'ok)
(defun code_change (_old state _extra) (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun drop-monitor-for (agent-id state)
  ;; If there's an existing row for this agent-id, demonitor and drop
  ;; the monitors-map entry so the replacement subscription starts clean.
  (case (ets:lookup (TABLE) agent-id)
    (() state)
    ((cons row _)
     (let* ((old-ref (element 4 row))
            (monitors (maps:get 'monitors state (map))))
       (erlang:demonitor old-ref (list 'flush))
       (maps:put 'monitors (maps:remove old-ref monitors) state)))))

(defun pattern-matches?
  ((#"*" _name) 'true)
  ((pattern name) (when (is_binary pattern))
   (case (suffix-star? pattern)
     ('true  (binary-starts-with? name (binary:part pattern 0
                                         (- (byte_size pattern) 1))))
     ('false (=:= pattern name)))))

(defun suffix-star? (pattern)
  (let ((sz (byte_size pattern)))
    (case sz
      (0 'false)
      (_ (=:= (binary:at pattern (- sz 1)) 42))))) ; 42 = `*`

(defun binary-starts-with? (subject prefix)
  (cond
    ((=:= prefix #"") 'true)
    ((< (byte_size subject) (byte_size prefix)) 'false)
    ('true (=:= (binary:part subject 0 (byte_size prefix)) prefix))))
