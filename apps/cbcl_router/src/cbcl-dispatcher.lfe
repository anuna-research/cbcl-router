;;;; Dispatcher gen_server.
;;;;
;;;; Responsibilities:
;;;;   - Accept submissions from cbcl-ingress-handler
;;;;   - Select an agent for the capability (least-loaded + RR)
;;;;   - Send dispatch-ask to that agent's process
;;;;   - Track in-flight work → visibility deadlines → redispatch on
;;;;     disconnect or timeout
;;;;
;;;; Current shape: single dispatcher process holding all state in
;;;; its gen_server state + a small ETS table for in-flight asks.
;;;;
;;;; TODO(per-capability-supervisor): move to per-capability
;;;; sub-supervisors once the shape is validated. This will give each
;;;; capability its own FIFO queue and restart policy (SPEC-001 REQ-011).

(defmodule cbcl-dispatcher
  (behaviour gen_server)
  (export
    ;; API
    (start_link 0)
    (submit 4)
    (ack-terminal 2))
  (export
    ;; gen_server callbacks
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-dispatcher) (MODULE) '() '()))

;; Submit an ask. Returns one of:
;;   {ok, ReceiptId, Seq, Capability, DispatchedTo}
;;   {error, unknown-dialect}
;;   {error, forbidden}
;;   {error, capacity-exceeded}
(defun submit (message bytes principal idempotency-key)
  (gen_server:call 'cbcl-dispatcher
    (tuple 'submit message bytes principal idempotency-key)))

;; Notify dispatcher that an agent has terminated a receipt.
(defun ack-terminal (agent-id message)
  (gen_server:cast 'cbcl-dispatcher
    (tuple 'terminal agent-id message)))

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
  (((tuple 'submit message bytes principal _idem) _from state)
   (case (derive-capability message)
     ((tuple 'ok capability)
      (case (cbcl-agent-registry:select-agent capability)
        ((tuple 'ok agent-id agent-pid)
         (let* ((receipt-id (generate-receipt-id))
                (seq        0))
           (cbcl-storage:append-ask receipt-id seq message bytes principal)
           (ets:insert 'cbcl-inflight
             (tuple receipt-id capability agent-id agent-pid (erlang:monotonic_time)))
           (send-dispatch agent-pid receipt-id bytes)
           (tuple 'reply
                  (tuple 'ok receipt-id seq capability agent-id)
                  state)))
        ((tuple 'error 'no-agent)
         (tuple 'reply (tuple 'error 'capacity-exceeded) state))))
     ((tuple 'error reason)
      (tuple 'reply (tuple 'error reason) state))))
  ((_request _from state)
   (tuple 'reply (tuple 'error 'unknown-request) state)))

(defun handle_cast
  (((tuple 'terminal agent-id message) state)
   (clear-inflight-for agent-id message)
   (tuple 'noreply state))
  ((_msg state)
   (tuple 'noreply state)))

(defun handle_info (_info state)
  (tuple 'noreply state))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra) (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun derive-capability (message)
  ;; SPEC-001 convention: capability = "<dialect>:<verb>". The verb is
  ;; the message content (e.g. "run" in `(ask @router "run" ...)`),
  ;; not the performative (`ask`).
  (let* ((dialect (maps:get 'dialect message 'undefined))
         (inner   (maps:get 'message message (map)))
         (content (maps:get 'content inner 'undefined)))
    (case (tuple dialect content)
      ((tuple 'undefined _)
       (tuple 'error 'no-dialect))
      ((tuple _ 'undefined)
       (tuple 'error 'no-content))
      ((tuple d (tuple 'string verb))
       (tuple 'ok (iolist_to_binary (list d #":" verb))))
      (_
       (tuple 'error 'verb-not-string)))))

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

(defun clear-inflight-for (_agent-id _message)
  ;; TODO: remove matching entry from 'cbcl-inflight', clear visibility deadline
  'ok)
