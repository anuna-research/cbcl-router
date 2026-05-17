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
    (ack-terminal 3))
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
;;   {ok, ReceiptId, Seq, Capability, DispatchedTo, IdempotentReplay, Status}
;;   {error, no-dialect}
;;   {error, no-content}
;;   {error, capacity-exceeded}
;;   {error, idempotency-conflict}                  ;; SPEC-011 cross-principal
;;
;; IdempotentReplay is a boolean: true iff the response is a same-principal
;; retry against an existing receipt with this idempotency-key (SPEC-011/
;; REQ-003 case 1); false on every other success path including meta and
;; submissions without an idempotency key.
;;
;; Status is one of <<"pending">>, <<"dispatched">>, <<"terminal">>
;; reflecting the receipt's actual state at response-generation time
;; (SPEC-011/REQ-003). Fresh ask dispatches → "dispatched" (the
;; inflight row exists by the time we return); fresh meta requests →
;; "terminal" (the synthetic reply was written synchronously); replays
;; → computed from the receipt log rows.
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
  (let ((inflight (ets:new 'cbcl-inflight
                    (list 'set 'protected 'named_table
                          (tuple 'keypos 1)))))
    (tuple 'ok (map 'inflight inflight
                    'next-seq 0))))

(defun handle_call
  (((tuple 'submit message bytes principal idem reply-to) _from state)
   ;; SPEC-011 v0.2.0: idempotency dedup applies ONLY to ask paths.
   ;; Meta requests (teach/query/subscribe) are content-idempotent at
   ;; the protocol layer (teach is content-addressed; query is read-
   ;; only; subscribe is set-membership) and don't need HTTP dedup.
   ;; Any Idempotency-Key on a meta request is ignored, but logged once
   ;; at debug level so operators can see misuse from producer SDKs.
   (cond
     ((=:= (maps:get 'kind message 'undefined) 'meta-message)
      (case idem
        ('undefined 'ok)
        (_
         (logger:debug
           "SPEC-011: idempotency key on meta request ignored: op=~p key=~p"
           (list (maps:get 'operation message 'undefined) idem))))
      (tuple 'reply (handle-meta message bytes principal reply-to) state))
     ('true
      (case (check-idempotency idem principal)
        ('fresh
         (case (derive-dialect-and-verb message)
           ((tuple 'ok dialect verb)
            (dispatch-to-agent dialect verb message bytes principal
                                idem state))
           ((tuple 'error reason)
            (tuple 'reply (tuple 'error reason) state))))
        ((tuple 'replay existing-receipt-id)
         ;; SPEC-011/REQ-003 case 1: same-principal retry. Reconstruct
         ;; the response from the receipt log's current state — REQ-003
         ;; mandates real current state, not placeholders.
         (tuple 'reply (build-replay-reply existing-receipt-id) state))
        ('conflict
         ;; SPEC-011/REQ-003 case 2: cross-principal collision.
         (tuple 'reply (tuple 'error 'idempotency-conflict) state))))))
  ((_request _from state)
   (tuple 'reply (tuple 'error 'unknown-request) state)))

;; SPEC-011/REQ-003 dedup check. Returns one of:
;;   fresh                            — key is unset or unused; proceed
;;   {replay, ReceiptId}              — same-principal retry; return existing
;;   conflict                          — different principal owns this key
;;
;; Principal normalisation: cbcl-auth returns a principal map; tests pass
;; bare binaries. Both must compare correctly. principal->id/1 yields the
;; binary id regardless of input shape.
(defun check-idempotency
  (('undefined _principal) 'fresh)
  ((key principal)
   (case (cbcl-storage:lookup-idempotency-key key)
     ((tuple 'error 'not-found) 'fresh)
     ((tuple 'ok existing-receipt-id existing-principal-id)
      (if (=:= existing-principal-id (principal->idem-id principal))
        (tuple 'replay existing-receipt-id)
        'conflict)))))

;; Reconstruct the {ok, ...} reply for an idempotent replay carrying the
;; receipt's ACTUAL current state per REQ-003 / ADR-003. Specifically:
;;
;;   - seq:         row 0 of the receipt (the original ask)
;;   - capability:  joined dialect:verb of the original ask, derived from
;;                  the persisted message map on row 0
;;   - dispatched_to: agent-id from cbcl-inflight if still in flight, OR
;;                  reconstructed from a terminal-row's lease (future);
;;                  null if never dispatched
;;   - status:      "pending" (only the ask row exists) |
;;                  "dispatched" (ask + tells, no terminal) |
;;                  "terminal" (a reply/error row exists)
;;
;; The contract: producers retrying observe the receipt's actual
;; lifecycle progress. No hardcoded "pending" or "replay" or "unknown"
;; placeholders.
(defun build-replay-reply (receipt-id)
  (let ((rows (case (cbcl-storage:get-receipt receipt-id)
                ((tuple 'ok rs) rs)
                (_              '()))))
    (tuple 'ok
           receipt-id
           0                                ;; seq — original ask
           (replay-capability rows)
           (replay-dispatched-to receipt-id rows)
           'true                            ;; idempotent_replay
           (replay-status rows))))

;; capability is the joined dialect:verb of the ORIGINAL ask. Recover by
;; finding the row with kind=ask (always row 0), parsing its persisted
;; bytes, deriving dialect/verb. If parsing fails or no ask row exists
;; (shouldn't happen for a stored receipt), return null — surfaced as
;; JSON null, distinguishable from a valid capability string.
(defun replay-capability (rows)
  (case (find-ask-row rows)
    ('none 'null)
    (ask-row
     (let ((bytes (element 3 ask-row)))
       (case (cbcl-parser:parse-message bytes)
         ((tuple 'ok message)
          (case (derive-dialect-and-verb message)
            ((tuple 'ok dialect verb) (join-capability dialect verb))
            (_ 'null)))
         (_ 'null))))))

;; dispatched_to is now persisted on the ask row at append time
;; (cbcl-storage:append-ask/7), so it survives terminal arrival. The
;; ask row's element 7 carries it. For meta paths and capacity-
;; exceeded paths (no agent dispatch), the field is 'undefined.
;;
;; Adversarial-review fix: previous version read from cbcl-inflight,
;; which gets cleared on terminal — terminal-state replays returned
;; null for dispatched_to even when the receipt was definitely
;; dispatched. REQ-003 case 1 forbids that. Now we read from the
;; persisted row.
(defun replay-dispatched-to (_receipt-id rows)
  (case (find-ask-row rows)
    ('none 'null)
    (ask-row
     (case (ask-row-dispatched-to ask-row)
       ('undefined 'null)
       (v          v)))))

;; status is the lifecycle stage inferred from row kinds + the ask
;; row's dispatched_to field:
;;
;;   - any reply or error row exists                 → "terminal"
;;   - ask row has non-null dispatched_to            → "dispatched"
;;     (this includes the in-flight window between dispatch and the
;;     agent's first tell — replays during that window correctly
;;     surface "dispatched", not "pending")
;;   - ask row's dispatched_to is null               → "pending"
;;     (e.g., a future capacity-pending path that persists the row
;;     before agent assignment; not produced under V1's synchronous-
;;     dispatch architecture)
;;
;; The dispatched_to-aware logic is required to honour REQ-003's
;; monotonic-state guarantee: producers retrying a fast-dispatched
;; receipt must not see status regress from "dispatched" (in the
;; fresh response) to "pending" (in the replay).
(defun replay-status (rows)
  (cond
    ((has-row-kind? rows 'reply) #"terminal")
    ((has-row-kind? rows 'error) #"terminal")
    ('true
     (case (find-ask-row rows)
       ('none #"pending")              ;; defensive — should never happen
       (ask-row
        (case (ask-row-dispatched-to ask-row)
          ('null      #"pending")
          ('undefined #"pending")
          (_agent-id  #"dispatched")))))))

;; Extract dispatched_to from an ask row's element 7. Defensive against
;; schema drift (older rows with fewer columns).
(defun ask-row-dispatched-to (ask-row)
  (case (catch (element 7 ask-row))
    ((tuple 'EXIT _) 'null)
    (v               v)))

(defun find-ask-row
  ((()) 'none)
  (((cons row tail))
   (case (element 2 row)
     ('ask row)
     (_   (find-ask-row tail)))))

(defun has-row-kind?
  ((() _kind) 'false)
  (((cons row tail) kind)
   (if (=:= (element 2 row) kind)
     'true
     (has-row-kind? tail kind))))

(defun handle_cast
  (((tuple 'terminal agent-id sender-pid message) state)
   (clear-inflight-for agent-id sender-pid message)
   (tuple 'noreply state))
  ((_msg state)
   (tuple 'noreply state)))

(defun handle_info (_info state)
  (tuple 'noreply state))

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
    ;; SPEC-011 v0.2.0: meta paths skip idempotency entirely; pass
    ;; 'undefined as the key so append-ask records it as null.
    (cbcl-storage:append-ask receipt-id seq message bytes principal
                              'undefined)
    (case (tuple name inner)
      ((tuple 'undefined _)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"teach-missing-define-name"))
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
      ((tuple _ 'undefined)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"teach-missing-define-body"))
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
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
          (tuple 'ok receipt-id seq capability #"router" 'false #"terminal")))))))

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
    ;; SPEC-011 v0.2.0: meta paths skip idempotency entirely.
    (cbcl-storage:append-ask receipt-id seq message bytes principal
                              'undefined)
    (cond
      ((andalso (=:= qtype #"list") (=:= dname 'undefined))
       (handle-query-list receipt-id reply-to)
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
      ((=:= qtype #"list")
       ;; The wire form is `(query (list))` with no name parameter, but
       ;; the parser's generic two-symbol query clause happily produces
       ;; a dname for `(list foo)`. Reject here rather than silently
       ;; treating an arg-bearing list query as a successful enumeration.
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"list-takes-no-arguments"))
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
      ((=/= qtype #"speak?")
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"unsupported-query-type"))
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
      ((=:= dname 'undefined)
       (write-meta-reply receipt-id reply-to
                         (tuple 'error #"query-missing-dialect-name"))
       (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
      ('true
       (case (cbcl-dialect-store:resolve-name dname)
         ((tuple 'error 'not-found)
          (write-meta-reply receipt-id reply-to
                            (tuple 'error #"router-does-not-speak"))
          (tuple 'ok receipt-id seq capability #"router" 'false #"terminal"))
         ((tuple 'ok digest)
          (case (cbcl-dialect-store:fetch digest)
            ((tuple 'ok row)
             (write-teach-back receipt-id reply-to row)
             (tuple 'ok receipt-id seq capability #"router" 'false #"terminal")))))))))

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

(defun dispatch-to-agent (dialect verb message bytes principal idem state)
  ;; Selection policy (SPEC-001 REQ-008):
  ;;   1. Thread affinity — if the inbound frame references a known
  ;;      in-flight thread whose original handler is still alive,
  ;;      route there so multi-turn / streaming work lands on the
  ;;      agent that already has context.
  ;;   2. Least-loaded — otherwise pick the agent advertising this
  ;;      dialect with the lowest in-flight count.
  (case (resolve-target dialect message)
    ((tuple 'ok agent-id agent-pid)
     (record-and-send agent-id agent-pid dialect verb
                       message bytes principal idem state))
    ('no-agent
     (tuple 'reply (tuple 'error 'capacity-exceeded) state))))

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
                        message bytes principal idem state)
  (let* ((receipt-id (generate-receipt-id))
         (seq        0)
         (capability (join-capability dialect verb)))
    ;; SPEC-011: claim the idempotency key atomically with receipt-id
    ;; generation. If the race-window check above (check-idempotency in
    ;; handle_call) missed a concurrent claimer, ets:insert_new returns
    ;; conflict here and we retry the dedup via the same check.
    (case (try-claim idem receipt-id principal)
      ('ok
       ;; Persist dispatched_to on the ask row so it survives terminal
       ;; arrival (which clears the cbcl-inflight row). Required for
       ;; REQ-003 case 1: replays of completed receipts must surface the
       ;; handling agent.
       (cbcl-storage:append-ask receipt-id seq message bytes principal
                                 idem agent-id)
       (ets:insert 'cbcl-inflight
         (tuple receipt-id capability agent-id agent-pid
                (erlang:monotonic_time)))
       (cbcl-agent-registry:incr-inflight agent-id)
       (send-dispatch agent-pid receipt-id bytes)
       ;; SPEC-011: status is "dispatched" — the inflight row exists by
       ;; the time we return, and the WS frame has been sent. Producers
       ;; that retry an in-flight receipt with the same key will observe
       ;; the same "dispatched" until a terminal arrives.
       (tuple 'reply
              (tuple 'ok receipt-id seq capability agent-id 'false
                     #"dispatched")
              state))
      ((tuple 'replay existing-receipt-id)
       ;; Lost the claim race to a concurrent same-principal submission.
       ;; Drop our generated receipt-id (it was never stored) and surface
       ;; the existing one.
       (tuple 'reply (build-replay-reply existing-receipt-id) state))
      ('conflict
       (tuple 'reply (tuple 'error 'idempotency-conflict) state))
      ('claim-retry-exhausted
       (tuple 'reply (tuple 'error 'claim-retry-exhausted) state)))))

;; Atomic claim helper called inside record-and-send. Undefined keys
;; always succeed. Non-undefined keys go through
;; cbcl-storage:claim-idempotency-key/3, which uses ets:insert_new
;; under the hood.
;;
;; Under the current single-dispatcher architecture, all submissions
;; reach this function via handle_call, which is serialised. The
;; (tuple 'replay …) and 'conflict branches here are therefore
;; reachable only via:
;;   (a) claim-retry-exhausted from a future retention-pressure path,
;;       which we translate to its own atom so ingress can return 503
;;       rather than 409; and
;;   (b) future architectures with multiple dispatcher shards or
;;       external claimers (none today).
;;
;; Principal normalisation via principal->id ensures map-vs-binary
;; parity between auth (map) and tests (binary).
(defun try-claim
  (('undefined _receipt-id _principal) 'ok)
  ((key receipt-id principal)
   (case (cbcl-storage:claim-idempotency-key key receipt-id
                                              (principal->idem-id principal))
     ((tuple 'ok 'claimed) 'ok)
     ((tuple 'conflict existing-receipt-id existing-principal-id)
      (if (=:= existing-principal-id (principal->idem-id principal))
        (tuple 'replay existing-receipt-id)
        'conflict))
     ((tuple 'error 'claim-retry-exhausted)
      ;; Storage gave up after bounded retries on a deleted-row race.
      ;; Distinct from cross-principal collision: this is a transient
      ;; storage condition, not an authorization issue. The ingress
      ;; handler maps it to 503 (Retry-After) rather than 409 — see
      ;; cbcl-ingress-handler. Adversarial-review fix: never surface a
      ;; storage race as an idempotency-conflict; that would mislead
      ;; the producer's debugger AND tell them a key is "taken" when
      ;; it isn't.
      'claim-retry-exhausted))))

;; SPEC-011 v0.2.0: claim-and-append helper removed. Meta paths skip
;; idempotency entirely; ask paths claim inside record-and-send.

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
;;
;; LENIENT — used by the CBCL reply-rendering path (write-meta-reply,
;; write-teach-back) where producing a "with-unknown-recipient" frame
;; is preferred to crashing the meta-reply path. Do NOT use this from
;; security-relevant comparisons (idempotency owner-tracking,
;; authorization decisions) — use principal->idem-id/1 instead.
(defun principal->id (p)
  (cond
    ((is_binary p) p)
    ((is_map p)
     (case (maps:get 'id p 'undefined)
       (b (when (is_binary b)) b)
       (_ #"unknown")))
    ('true #"unknown")))

;; STRICT principal-id extractor for idempotency owner tracking
;; (SPEC-011 REQ-003). Unlike principal->id, this function RAISES on a
;; malformed principal rather than returning a colliding sentinel. The
;; sentinel-based version would let two distinct misconfigured
;; principals collapse to the same <<"unknown">> owner, silently
;; merging their requests for idempotency purposes. Raising surfaces
;; the misconfiguration as a 500 instead.
(defun principal->idem-id (p)
  (cond
    ((is_binary p) p)
    ((is_map p)
     (case (maps:get 'id p 'undefined)
       (b (when (is_binary b)) b)
       (_ (error (tuple 'principal-id-malformed p)))))
    ('true (error (tuple 'principal-id-malformed p)))))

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

(defun send-dispatch (agent-pid receipt-id bytes)
  (let ((enriched (inject-thread bytes receipt-id)))
    (logger:info "dispatch → agent-pid=~p receipt=~s"
                 (list agent-pid receipt-id))
    (erlang:send agent-pid (tuple 'dispatch-ask receipt-id enriched))))

;; Minimal string-level injection: add `:thread "<id>"` right before
;; the final `))` of the (lang <dialect> (perf @x ... )) envelope so
;; the agent can echo `:thread "<id>"` in its reply and storage can
;; key both messages under the same receipt.
;;
;; This is intentionally crude — the shape of the input is known
;; (canonical CBCL with exactly two trailing close-parens on
;; dialect-wrapped asks). A real implementation parses, rebuilds, and
;; re-canonicalises.
(defun inject-thread (bytes receipt-id)
  (let ((sz (byte_size bytes)))
    (case sz
      (n (when (>= n 2))
       (let* ((prefix (binary:part bytes 0 (- n 2)))
              (suffix (binary:part bytes (- n 2) 2))
              (kw     (iolist_to_binary
                       (list #" :thread \"" receipt-id #"\""))))
         (iolist_to_binary (list prefix kw suffix))))
      (_ bytes))))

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
                   (_                 'undefined))))
    (case thread
      ('undefined 'ok)
      (_
       (case (ets:lookup 'cbcl-inflight thread)
         (() 'ok)
         ((cons row _)
          (let ((dispatched-aid (element 3 row))
                (dispatched-pid (element 4 row)))
            (case (and (=:= dispatched-aid sender-aid)
                       (orelse (=:= sender-pid 'undefined)
                               (=:= dispatched-pid sender-pid))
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
