;;;; Dispatcher gen_server.
;;;;
;;;; Responsibilities:
;;;;   - Accept submissions from cbcl-ingress-handler
;;;;   - Handle CBCL meta-messages addressed to the substrate (the
;;;;     router) — SPEC-009 dialect distribution. Specifically:
;;;;       * (meta (teach @router (define ...)))
;;;;         → store the inner define in cbcl-dialect-store
;;;;       * (meta (teach @<agent> (define ...)))
;;;;         → forward to the agent via normal agent dispatch
;;;;       * (meta (query (speak? <name>)))
;;;;         → reply (meta (teach @<asker> (define <name> ...))) if
;;;;           the router has it; reply error otherwise
;;;;   - For non-meta dialect-wrapped frames, select an agent that
;;;;     advertises the dialect and forward
;;;;   - Track in-flight work → visibility deadlines → redispatch on
;;;;     disconnect or timeout (TODO)
;;;;
;;;; SPEC-009 collapse: routing matches on dialect identity, not on
;;;; `<dialect>:<verb>` capability strings. The `capability` field in
;;;; responses is kept as `<dialect>:<verb>` for client compatibility
;;;; but is derived from the frame, not looked up in the registry.

(defmodule cbcl-dispatcher
  (behaviour gen_server)
  (export
    ;; API
    (start_link 0)
    (submit 4)
    (submit 5)
    (ack-terminal 2)
    (ack-terminal 3)
    (redispatch 1)
    (heartbeat 3))
  (export
    ;; gen_server callbacks
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun ROUTER-RECIPIENT () #"router")

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-dispatcher) (MODULE) '() '()))

;; Submit an ask or meta-message. Returns one of:
;;   {ok, ReceiptId, Seq, Capability, DispatchedTo}
;;   {error, no-dialect}
;;   {error, no-content}
;;   {error, capacity-exceeded}
;;
;; submit/4 uses the auth principal as the CBCL reply recipient for
;; meta replies. WebSocket callers should use submit/5 to override
;; reply-to with the registered agent-id — auth principal and
;; agent-id can diverge (one session, one auth credential, free
;; choice of agent-id at hello time), and replies must be addressed
;; to the agent's hello name, not their auth identity.
(defun submit (message bytes principal idempotency-key)
  (submit message bytes principal idempotency-key principal))

(defun submit (message bytes principal idempotency-key reply-to)
  (gen_server:call 'cbcl-dispatcher
    (tuple 'submit message bytes principal idempotency-key reply-to)))

;; Notify dispatcher that an agent has terminated a receipt.
;; ack-terminal/3 takes the sender pid so the dispatcher can reject
;; terminals coming from a stale session (e.g. an old WS pid for an
;; agent-id that has since reconnected — same id, different pid).
;; The /2 form is kept for back-compat and skips the pid check.
(defun ack-terminal (agent-id message)
  (ack-terminal agent-id 'undefined message))

(defun ack-terminal (agent-id sender-pid message)
  (gen_server:cast 'cbcl-dispatcher
    (tuple 'terminal agent-id sender-pid message)))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  (let ((inflight  (ets:new 'cbcl-inflight
                     (list 'set 'protected 'named_table
                           (tuple 'keypos 1))))
        (ttl       (application:get_env 'cbcl_router 'lease_ttl_ms 30000))
        (interval  (application:get_env 'cbcl_router 'lease_sweep_ms 5000))
        (max-fence (application:get_env 'cbcl_router 'lease_max_fence 5))
        (max-life  (application:get_env 'cbcl_router 'lease_max_lifetime_ms 300000)))
    ;; REQ-007: periodic lease sweep redispatches silent leases and gives up at
    ;; the fence cap (bounded redispatch). Config via application env.
    (schedule-sweep interval)
    (tuple 'ok (map 'inflight          inflight
                    'next-seq          0
                    'lease-ttl         ttl
                    'lease-interval    interval
                    'lease-max-fence   max-fence
                    'lease-max-life-ms max-life))))

(defun schedule-sweep (interval)
  (erlang:send_after interval (self) 'sweep-leases))

(defun handle_call
  (((tuple 'submit message bytes principal _idem reply-to) _from state)
   (if (=:= (maps:get 'kind message 'undefined) 'meta-message)
     (tuple 'reply (handle-meta message bytes principal reply-to) state)
     (case (derive-dialect-and-verb message)
       ((tuple 'ok dialect verb)
        (dispatch-to-agent dialect verb message bytes principal state))
       ((tuple 'error reason)
        (tuple 'reply (tuple 'error reason) state)))))
  ;; REQ-007: redispatch runs in the server so it owns the protected
  ;; cbcl-inflight table.
  (((tuple 'redispatch receipt-id) _from state)
   (tuple 'reply (do-redispatch receipt-id) state))
  ;; test/ops hook: force a lease sweep with an explicit ttl (ms).
  (((tuple 'sweep-leases ttl) _from state)
   (tuple 'reply (do-sweep ttl (maps:get 'lease-max-fence state)) state))
  ;; REQ-007: an executing agent refreshes its lease so the sweep won't
  ;; redispatch it; bounded by the max lifetime.
  (((tuple 'heartbeat receipt-id aid pid) _from state)
   (tuple 'reply (do-heartbeat receipt-id aid pid (maps:get 'lease-max-life-ms state)) state))
  ((_request _from state)
   (tuple 'reply (tuple 'error 'unknown-request) state)))

(defun handle_cast
  (((tuple 'terminal agent-id sender-pid message) state)
   (clear-inflight-for agent-id sender-pid message)
   (tuple 'noreply state))
  ((_msg state)
   (tuple 'noreply state)))

(defun handle_info
  (('sweep-leases state)
   (do-sweep (maps:get 'lease-ttl state) (maps:get 'lease-max-fence state))
   (schedule-sweep (maps:get 'lease-interval state))
   (tuple 'noreply state))
  ((_info state)
   (tuple 'noreply state)))

;; REQ-007: redispatch leases idle longer than ttl; once the fence reaches the
;; cap, give up (delete + decr + log) rather than redispatch forever. Returns
;; the number of leases acted on.
(defun do-sweep (ttl max-fence)
  (let ((now (erlang:monotonic_time)))
    (lists:foldl
      (lambda (row acc)
        (let ((receipt (element 1 row))
              (idle-ms  (erlang:convert_time_unit
                          (- now (element 5 row)) 'native 'millisecond)))
          (if (>= idle-ms ttl)
            (if (>= (element 6 row) max-fence)
              (progn (fail-lease receipt row) (+ acc 1))
              (progn (do-redispatch receipt) (+ acc 1)))
            acc)))
      0
      (ets:tab2list 'cbcl-inflight))))

(defun fail-lease (receipt row)
  (ets:delete 'cbcl-inflight receipt)
  (cbcl-agent-registry:decr-inflight (element 3 row))
  ;; CON-003: lease exhaustion ⇒ a failure receipt the producer can read back.
  (let ((msg   (map 'kind         'simple-message
                    'performative #"error"
                    'content      (tuple 'string #"lease-exhausted")
                    'params       (map #"thread" (tuple 'string receipt))))
        (bytes (iolist_to_binary
                 (list #"(error @router \"lease-exhausted\" :thread \""
                       receipt #"\")"))))
    (cbcl-storage:append-terminal 'error msg bytes))
  (cbcl-wire-obs:record_lease_failover)   ; OBS-002
  (logger:warning "lease exhausted receipt=~s fence=~p — failure receipt written"
                  (list receipt (element 6 row))))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra) (tuple 'ok state))

;; --------------------------------------------------------------------
;; meta-message handling (SPEC-009)
;; --------------------------------------------------------------------

(defun handle-meta (message bytes principal reply-to)
  (case (maps:get 'operation message #"other")
    (#"teach" (handle-teach message bytes principal reply-to))
    (#"query" (handle-query message bytes principal reply-to))
    (_        (tuple 'error 'unsupported-meta))))

(defun handle-teach (message bytes principal reply-to)
  (let ((recipient (maps:get 'recipient message 'undefined))
        (name      (maps:get 'dialect_name message 'undefined))
        (inner     (maps:get 'inner message 'undefined)))
    (cond
      ((=:= recipient (ROUTER-RECIPIENT))
       (teach-router name inner message bytes principal reply-to))
      ((=:= recipient 'undefined)
       (tuple 'error 'teach-missing-recipient))
      ('true
       (forward-teach-to-agent recipient message bytes principal)))))

(defun teach-router (name inner message bytes principal reply-to)
  (let* ((receipt-id (generate-receipt-id))
         (seq        0)
         (capability #"meta:teach"))
    (cbcl-storage:append-ask receipt-id seq message bytes principal)
    (case (tuple name inner)
      ((tuple 'undefined _)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"teach-missing-define-name"))
       (tuple 'ok receipt-id seq capability #"router"))
      ((tuple _ 'undefined)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"teach-missing-define-body"))
       (tuple 'ok receipt-id seq capability #"router"))
      (_
       (case (cbcl-dialect-store:teach name inner principal)
         ((tuple 'ok digest)
          ;; SPEC-009 slice 2: announce to subscribers whose pattern
          ;; matches the new dialect name. The store keeps a canonical
          ;; rendering of the inner define; we wrap it as a teach
          ;; addressed to each subscriber's agent-id.
          (announce-to-subscribers name)
          (write-meta-reply receipt-id reply-to
                            (tuple 'ok (list (tuple #"digest" digest)
                                             (tuple #"name"   name))))
          (tuple 'ok receipt-id seq capability #"router")))))))

(defun announce-to-subscribers (name)
  (case (cbcl-dialect-store:resolve-name name)
    ((tuple 'error 'not-found) 'ok)   ;; should never happen — just stored
    ((tuple 'ok digest)
     (case (cbcl-dialect-store:fetch digest)
       ((tuple 'error 'not-found) 'ok)
       ((tuple 'ok row)
        (let ((define-bytes (element 4 row)))
          (lists:foreach
            (lambda (sub)
              (push-teach-to-subscriber
                (element 1 sub) (element 2 sub) define-bytes))
            (cbcl-subscription-store:matching name))))))))

(defun push-teach-to-subscriber (agent-id pid define-bytes)
  (let ((frame (iolist_to_binary
                 (list #"(meta (teach @" agent-id #" "
                       define-bytes #"))"))))
    (erlang:send pid (tuple 'push-teach frame))))

(defun forward-teach-to-agent (recipient _message _bytes _principal)
  ;; Proxy `(meta (teach @<agent-id> ...))` to the named agent.
  ;; Recipient is an agent identifier, not a dialect — look it up
  ;; directly by id. (Using select-agent/1 here would search by
  ;; advertised dialect and either miss connected agents that don't
  ;; happen to advertise a dialect named after themselves, or hit
  ;; the wrong agent if some unrelated one advertises a dialect with
  ;; that name.)
  ;;
  ;; Slice 3 will implement push-to-WebSocket here; for now signal
  ;; that the capability exists but is not yet wired.
  (case (cbcl-agent-registry:find-by-id recipient)
    ((tuple 'ok _agent-id _agent-pid)
     (tuple 'error #"agent-teach-proxy-not-implemented"))
    ((tuple 'error 'no-agent)
     (tuple 'error 'no-agent-for-recipient))))

(defun handle-query (message bytes principal reply-to)
  ;; SPEC-009 slice 1 supports the `speak?` query type with a single
  ;; dialect name. Slice 3 adds `list` for enumeration. Resolve against
  ;; the router's store.
  (let* ((receipt-id (generate-receipt-id))
         (seq        0)
         (capability #"meta:query")
         (qtype      (maps:get 'query_type message 'undefined))
         (dname      (maps:get 'dialect_name message 'undefined)))
    (cbcl-storage:append-ask receipt-id seq message bytes principal)
    (cond
      ((andalso (=:= qtype #"list") (=:= dname 'undefined))
       (handle-query-list receipt-id reply-to)
       (tuple 'ok receipt-id seq capability #"router"))
      ((=:= qtype #"list")
       ;; The wire form is `(query (list))` with no name parameter, but
       ;; the parser's generic two-symbol query clause happily produces
       ;; a dname for `(list foo)`. Reject here rather than silently
       ;; treating an arg-bearing list query as a successful enumeration.
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"list-takes-no-arguments"))
       (tuple 'ok receipt-id seq capability #"router"))
      ((=/= qtype #"speak?")
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"unsupported-query-type"))
       (tuple 'ok receipt-id seq capability #"router"))
      ((=:= dname 'undefined)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"query-missing-dialect-name"))
       (tuple 'ok receipt-id seq capability #"router"))
      ('true
       (case (cbcl-dialect-store:resolve-name dname)
         ((tuple 'error 'not-found)
          (write-meta-reply receipt-id reply-to
                            (tuple 'error #"router-does-not-speak"))
          (tuple 'ok receipt-id seq capability #"router"))
         ((tuple 'ok digest)
          (case (cbcl-dialect-store:fetch digest)
            ((tuple 'ok row)
             (write-teach-back receipt-id reply-to row)
             (tuple 'ok receipt-id seq capability #"router")))))))))

(defun handle-query-list (receipt-id reply-to)
  ;; Reply with a space-separated list of every dialect name in the
  ;; store plus a count so an empty store is unambiguous. Names are
  ;; parser symbols, so they cannot contain spaces; this keeps the
  ;; response on the existing key=value renderer until the protocol
  ;; needs richer rows (digest, principal, registered-at).
  (let* ((rows  (cbcl-dialect-store:list-all))
         (names (lists:map (lambda (r) (element 2 r)) rows))
         (joined (iolist_to_binary (lists:join #" " names))))
    (write-meta-reply receipt-id reply-to
                      (tuple 'ok (list (tuple #"names" joined)
                                       (tuple #"count" (length names)))))))

;; --------------------------------------------------------------------
;; agent dispatch (non-meta dialect-wrapped frames)
;; --------------------------------------------------------------------

(defun dispatch-to-agent (dialect verb message bytes principal state)
  ;; Selection policy (SPEC-001 REQ-008):
  ;;   1. Thread affinity — if the inbound frame references a known
  ;;      in-flight thread whose original handler is still alive,
  ;;      route there so multi-turn / streaming work lands on the
  ;;      agent that already has context.
  ;;   2. Least-loaded — otherwise pick the agent advertising this
  ;;      dialect with the lowest in-flight count.
  (let* ((t0     (erlang:monotonic_time 'microsecond))
         (target (resolve-target dialect message))
         (us     (- (erlang:monotonic_time 'microsecond) t0)))
    (cbcl-wire-obs:record_selection_latency us)   ; OBS-003 / NFR-002
    (case target
      ((tuple 'ok agent-id agent-pid)
       (record-and-send agent-id agent-pid dialect verb
                         message bytes principal state))
      ('no-agent
       ;; CON-003: no capable authorized agent advertises this dialect — a
       ;; structured no-handler result (distinct from capacity/backpressure).
       (tuple 'reply (tuple 'error (tuple 'no-handler dialect)) state)))))

(defun resolve-target (dialect message)
  ;; Thread affinity first, then fall back to least-loaded. The
  ;; affinity target must still advertise the inbound frame's
  ;; dialect — a producer threading a follow-up in dialect Y for a
  ;; receipt originally handled in dialect X would otherwise smuggle
  ;; dialect-Y work to an X-only agent that can't perform it.
  (case (thread-affinity-target message)
    ((tuple 'ok aid apid)
     (case (cbcl-agent-registry:agent-speaks? aid dialect)
       ('true  (tuple 'ok aid apid))
       ('false (least-loaded-target dialect))))
    ('miss (least-loaded-target dialect))))

(defun least-loaded-target (dialect)
  (case (cbcl-agent-registry:select-agent dialect)
    ((tuple 'ok aid apid)     (tuple 'ok aid apid))
    ((tuple 'error 'no-agent) 'no-agent)))

(defun thread-affinity-target (message)
  (let* ((inner  (maps:get 'message message message))
         (params (maps:get 'params inner #m()))
         (thread (case (maps:get #"thread" params 'undefined)
                   ((tuple 'string b) b)
                   (_                 'undefined))))
    (case thread
      ('undefined 'miss)
      (_
       (case (ets:lookup 'cbcl-inflight thread)
         (() 'miss)
         ((cons row _)
          (let ((aid  (element 3 row))
                (apid (element 4 row)))
            (case (erlang:is_process_alive apid)
              ('true  (tuple 'ok aid apid))
              ('false 'miss)))))))))

(defun record-and-send (agent-id agent-pid dialect verb
                        message bytes principal state)
  (if (cbcl-authz:revoked? agent-id dialect)
    ;; CON-006: re-check authorization at dispatch — a grant revoked after the
    ;; agent advertised must not receive routed asks.
    (tuple 'reply (tuple 'error (tuple 'no-handler dialect)) state)
    (do-record-and-send agent-id agent-pid dialect verb message bytes principal state)))

(defun do-record-and-send (agent-id agent-pid dialect verb
                           message bytes principal state)
  (let* ((receipt-id (generate-receipt-id))
         (seq        0)
         (capability (join-capability dialect verb)))
    ;; SPEC-012 REQ-004 / ADR-006(e): mint a FRESH canonical ask re-addressed to
    ;; the chosen agent with the receipt threaded — never byte-edit the
    ;; producer's submitted bytes. The original bytes are what we log.
    (case (cbcl-readdress:readdress message agent-id receipt-id 1)
      ((tuple 'ok dispatch-bytes)
       (cbcl-storage:append-ask receipt-id seq message bytes principal)
       ;; lease row: {receipt, capability, aid, pid, ts, fence, message, dialect,
       ;; created-ts}. fence starts at 1 (REQ-007); ts is refreshed by heartbeat
       ;; (so an active agent isn't redispatched); created-ts bounds total
       ;; lifetime so heartbeats can't hold a lease forever; message+dialect let
       ;; redispatch re-select + re-mint on silence/failover.
       (let ((now (erlang:monotonic_time)))
         (ets:insert 'cbcl-inflight
           (tuple receipt-id capability agent-id agent-pid
                  now 1 message dialect now)))
       (cbcl-agent-registry:incr-inflight agent-id)
       (record-selection receipt-id dialect agent-id)
       (send-dispatch agent-pid receipt-id dispatch-bytes)
       (tuple 'reply
              (tuple 'ok receipt-id seq capability agent-id)
              state))
      ((tuple 'error reason)
       (logger:warning "readdress failed receipt=~s reason=~p"
                       (list receipt-id reason))
       (tuple 'reply (tuple 'error (tuple 'readdress-failed reason)) state)))))

;; SPEC-012 REQ-007: redispatch a routed ask on agent silence/failure. Bump the
;; lease fence, re-select a capable agent, re-mint the ask to it, and update the
;; lease. The previously-dispatched agent's late reply now bears a stale fence
;; and is rejected by clear-inflight-for — failover without double-acceptance.
;; Callable by a lease-expiry timer or operationally. -> {ok, NewAid, NewFence}
;; | {error, Reason}. Routed through the server (the cbcl-inflight table is
;; protected and owned by it).
(defun redispatch (receipt-id)
  (gen_server:call 'cbcl-dispatcher (tuple 'redispatch receipt-id)))

;; REQ-007: an executing agent heartbeats to keep its lease alive (the sweep
;; will not redispatch a lease whose ts is fresh). Refused once the lease passes
;; its max lifetime, so heartbeats cannot hold a lease forever. -> 'ok | 'expired
;; | 'no-such-receipt.
(defun heartbeat (receipt-id agent-id pid)
  (gen_server:call 'cbcl-dispatcher (tuple 'heartbeat receipt-id agent-id pid)))

(defun do-heartbeat (receipt-id sender-aid sender-pid max-life-ms)
  (case (ets:lookup 'cbcl-inflight receipt-id)
    (() 'no-such-receipt)
    ((cons row _)
     (cond
       ;; only the agent actually holding the lease may refresh it — otherwise
       ;; any authed agent that learns a receipt id could keep another agent's
       ;; stalled lease alive and suppress its redispatch.
       ((not (andalso (=:= (element 3 row) sender-aid)
                      (=:= (element 4 row) sender-pid)))
        'wrong-agent)
       ((>= (erlang:convert_time_unit (- (erlang:monotonic_time) (element 9 row))
                                      'native 'millisecond)
            max-life-ms)
        'expired)
       ('true
        (ets:insert 'cbcl-inflight (setelement 5 row (erlang:monotonic_time)))
        'ok)))))

(defun do-redispatch (receipt-id)
  (case (ets:lookup 'cbcl-inflight receipt-id)
    (() (tuple 'error 'no-such-receipt))
    ((cons row _)
     (let ((capability (element 2 row))
           (old-aid    (element 3 row))
           (new-fence  (+ 1 (element 6 row)))
           (message    (element 7 row))
           (dialect    (element 8 row))
           (created-ts (element 9 row)))
       (case (cbcl-agent-registry:select-agent dialect)
         ((tuple 'ok new-aid new-pid)
          ;; CON-006: don't redispatch to an agent whose grant was revoked.
          (if (cbcl-authz:revoked? new-aid dialect)
            (tuple 'error 'no-handler)
            (case (cbcl-readdress:readdress message new-aid receipt-id new-fence)
              ((tuple 'ok bytes)
               (cbcl-agent-registry:decr-inflight old-aid)
               (cbcl-agent-registry:incr-inflight new-aid)
               (ets:insert 'cbcl-inflight
                 (tuple receipt-id capability new-aid new-pid
                        (erlang:monotonic_time) new-fence message dialect created-ts))
               (record-selection receipt-id dialect new-aid)
               (send-dispatch new-pid receipt-id bytes)
               (tuple 'ok new-aid new-fence))
              (err err))))
         ((tuple 'error 'no-agent) (tuple 'error 'no-agent)))))))

;; SPEC-012 REQ-004 / OBS-003: record the routing-selection decision for audit.
;; V1 is a structured log line; the externally-verifiable (CT-style, RFC 9162)
;; append-only log is a documented forward path, out of scope for V1.
(defun record-selection (receipt-id dialect agent-id)
  (logger:info "selection receipt=~s dialect=~s chosen=~s"
               (list receipt-id dialect agent-id)))

;; --------------------------------------------------------------------
;; reply synthesis
;; --------------------------------------------------------------------

;; Plain reply for control/error responses: (reply @<asker> "<status>" :k v ...).
;; `asker` is normalised to a binary id — the auth layer returns a
;; principal map (#{id, iss, scope}) while tests pass bare binaries.
(defun write-meta-reply (receipt-id asker-in result)
  (let* ((asker  (principal->id asker-in))
         (status (case result
                   ((tuple 'ok _)    #"ok")
                   ((tuple 'error _) #"error")))
         (kvs    (case result
                   ((tuple 'ok params)    params)
                   ((tuple 'error reason) (list (tuple #"reason" reason)))))
         (kvs+   (cons (tuple #"thread" receipt-id) kvs))
         (params-ast (params-as-ast kvs+))
         (message    (map 'kind         'simple-message
                          'performative #"reply"
                          'recipient    asker
                          'content      (tuple 'string status)
                          'params       params-ast))
         (bytes      (render-reply-bytes asker status kvs+)))
    (cbcl-storage:append-terminal 'reply message bytes)))

;; Answer (meta (query (speak? X))) by teaching the stored define back.
;; The body field of the row is already canonical bytes from the store.
(defun write-teach-back (receipt-id asker-in row)
  (let* ((asker        (principal->id asker-in))
         (define-bytes (element 4 row))
         (bytes        (iolist_to_binary
                         (list #"(meta (teach @" asker #" "
                               define-bytes #"))")))
         (message      (map 'kind         'meta-message
                            'operation    #"teach"
                            'recipient    asker
                            'inner        (element 3 row)
                            'dialect_name (element 2 row)
                            'params       (map #"thread"
                                               (tuple 'string receipt-id)))))
    (cbcl-storage:append-terminal 'reply message bytes)))

;; Principal normalisation. cbcl-auth returns #{id, iss, scope} on
;; successful authentication; tests and internal callers may pass a
;; bare binary id. Returns the binary id, or <<"unknown">> as a last
;; resort so we still produce a syntactically valid CBCL frame.
(defun principal->id (p)
  (cond
    ((is_binary p) p)
    ((is_map p)
     (case (maps:get 'id p 'undefined)
       (b (when (is_binary b)) b)
       (_ #"unknown")))
    ('true #"unknown")))

(defun render-reply-bytes (recipient status kvs)
  (let ((kvs-iol (lists:map
                   (lambda (kv)
                     (iolist_to_binary
                       (list #" :" (element 1 kv)
                             #" \"" (escape-string (element 2 kv)) #"\"")))
                   kvs)))
    (iolist_to_binary
      (list #"(reply @" recipient #" \"" status #"\"" kvs-iol #")"))))

(defun escape-string (v)
  (let ((bin (cond
               ((is_binary v)  v)
               ((is_integer v) (integer_to_binary v))
               ('true          (iolist_to_binary (io_lib:format "~p" (list v)))))))
    (binary:replace
      (binary:replace bin #"\\" #"\\\\" (list 'global))
      #"\"" #"\\\"" (list 'global))))

(defun params-as-ast (kvs)
  (maps:from_list
    (lists:map
      (lambda (kv)
        (let ((v (element 2 kv)))
          (tuple (element 1 kv)
                 (cond
                   ((is_binary v)  (tuple 'string v))
                   ((is_integer v) (tuple 'integer v))
                   ('true          (tuple 'string
                                          (iolist_to_binary
                                            (io_lib:format "~p" (list v)))))))))
      kvs)))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun derive-dialect-and-verb (message)
  ;; The frame must be dialect-wrapped (`(lang <name> (perf ...))`).
  ;; Verb is the simple-message content (the second positional in
  ;; `(perf @x "verb" ...)`), not the performative.
  (let* ((dialect (maps:get 'dialect message 'undefined))
         (inner   (maps:get 'message message (map)))
         (content (maps:get 'content inner 'undefined)))
    (case (tuple dialect content)
      ((tuple 'undefined _)
       (tuple 'error 'no-dialect))
      ((tuple _ 'undefined)
       (tuple 'error 'no-content))
      ((tuple d (tuple 'string verb))
       (tuple 'ok d verb))
      (_
       (tuple 'error 'verb-not-string)))))

(defun join-capability (dialect verb)
  (iolist_to_binary (list dialect #":" verb)))

(defun generate-receipt-id ()
  (let ((rand (crypto:strong_rand_bytes 8)))
    (iolist_to_binary
      (list #"rcp-" (binary:encode_hex rand)))))

;; The bytes are the re-addressed canonical frame minted by cbcl-readdress
;; (REQ-004) — sent verbatim; no byte-mutation here (ADR-006(e)).
(defun send-dispatch (agent-pid receipt-id bytes)
  (logger:info "dispatch → agent-pid=~p receipt=~s"
               (list agent-pid receipt-id))
  (erlang:send agent-pid (tuple 'dispatch-ask receipt-id bytes)))

(defun clear-inflight-for (sender-aid sender-pid message)
  ;; A terminal frame echoes the receipt id back in `:thread`. We use
  ;; it to drop the in-flight row and decrement the dispatched
  ;; agent's counter — but only if the sender matches the row AND
  ;; that row represents work owned by the agent's current session.
  ;; Three guards:
  ;;
  ;;   1. Sender agent-id must match the row's dispatched-aid.
  ;;      Otherwise a connected agent that learned a receipt id
  ;;      could forge a terminal echoing that thread to corrupt
  ;;      another agent's load accounting.
  ;;
  ;;   2. Sender pid must match the row's dispatched-pid (when the
  ;;      sender pid is known). Otherwise a fake terminal from a
  ;;      different pid of the same agent-id would still match.
  ;;
  ;;   3. The agent's CURRENT pid in the registry must equal the
  ;;      row's dispatched-pid. Without this, a late terminal from
  ;;      a stale session (agent reconnected — same agent-id, new
  ;;      pid; old receipt still queued at the old pid) would pass
  ;;      checks 1+2 and decrement the NEW session's counter, which
  ;;      no longer represents the old work. The old session's
  ;;      counter was reset to 0 at reconnect; its in-flight rows
  ;;      are orphaned and should be skipped here.
  ;;
  ;; sender-pid = undefined disables the pid checks (for the legacy
  ;; ack-terminal/2 path; current callers use /3 with self()).
  (let* ((inner  (maps:get 'message message message))
         (params (maps:get 'params inner
                           (maps:get 'params message #m())))
         (thread (case (maps:get #"thread" params 'undefined)
                   ((tuple 'string b) b)
                   (_                 'undefined)))
         ;; echoed fence (REQ-007/ADR-007); 'undefined if the terminal omits it
         (efence (case (maps:get #"fence" params 'undefined)
                   ((tuple 'integer n) n)
                   (_                  'undefined))))
    (case thread
      ('undefined 'ok)
      (_
       (case (ets:lookup 'cbcl-inflight thread)
         (() 'ok)
         ((cons row _)
          (let* ((dispatched-aid (element 3 row))
                 (dispatched-pid (element 4 row))
                 (lease   (cbcl-lease:new thread dispatched-aid
                                          dispatched-pid (element 6 row)))
                 ;; legacy ack-terminal/2 path (sender-pid undefined) skips the
                 ;; pid check by matching the row's pid; /3 callers pass self().
                 (chk-pid (if (=:= sender-pid 'undefined)
                            dispatched-pid sender-pid)))
            ;; The decision is the tested cbcl-lease:accept? — (receipt, aid,
            ;; pid) match AND the MANDATORY current fence (no leniency: the hub
            ;; always mints :fence, so a fence-omitting or stale-fence reply is
            ;; rejected, REQ-007/ADR-007) — plus the current-session guard.
            (case (and (=:= 'ok (cbcl-lease:accept? lease thread sender-aid
                                                    chk-pid efence))
                       (current-session? dispatched-aid dispatched-pid))
              ('true
               (ets:delete 'cbcl-inflight thread)
               (cbcl-agent-registry:decr-inflight dispatched-aid))
              ('false 'ok)))))))))

(defun current-session? (agent-id dispatched-pid)
  ;; True iff the agent is still registered with the same pid that
  ;; received this dispatch. After a reconnect the registry holds a
  ;; new pid; old in-flight rows pointing to the dead session are
  ;; orphans and must not touch the new session's load counter.
  (case (cbcl-agent-registry:find-by-id agent-id)
    ((tuple 'ok _aid current-pid) (=:= current-pid dispatched-pid))
    (_ 'false)))
