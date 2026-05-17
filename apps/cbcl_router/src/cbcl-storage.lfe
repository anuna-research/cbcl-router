;;;; Storage gen_server — append-only receipt log.
;;;;
;;;; Current shape: ETS-backed, in-memory only. Lost on restart. This
;;;; is the skeleton — real implementation will swap to Mnesia (for
;;;; BEAM-native distributed storage) or esqlite3 (for sqlite parity
;;;; with cbcl-router Rust).
;;;;
;;;; Receipt-log table shape:
;;;;   {(receipt_id, seq), kind, bytes, timestamp, principal,
;;;;    idempotency_key, dispatched_to}
;;;; kind ∈ {ask, tell, reply, error}
;;;;
;;;; - idempotency_key is 'undefined for rows submitted without the
;;;;   header or for rows other than the initial ask (tells, terminals
;;;;   don't carry producer-side idempotency).
;;;; - dispatched_to is the agent-id that the dispatcher assigned this
;;;;   receipt to (set on the ask row only). It is 'undefined for meta
;;;;   paths (synthetic reply, no agent dispatch) and for rows other
;;;;   than the initial ask. It SURVIVES terminal — the cbcl-inflight
;;;;   ETS table is cleared on terminal, but this field persists, so
;;;;   idempotent replays of completed receipts can report which agent
;;;;   handled the work (SPEC-011 REQ-003 case 1).
;;;;
;;;; Idempotency-index table shape (SPEC-011):
;;;;   {idempotency_key, receipt_id, principal}
;;;; Atomicity invariant: ets:insert_new/2 on this table is the
;;;; serialising primitive — concurrent submissions racing on the same
;;;; key produce exactly one winner, and the loser is steered into the
;;;; replay path by lookup-after-failure.

(defmodule cbcl-storage
  (behaviour gen_server)
  (export
    (start_link 0)
    (append-ask 5)
    (append-ask 6)
    (append-ask 7)
    (append-tell 2)
    (append-terminal 3)
    (get-receipt 1)
    (claim-idempotency-key 3)
    ;; /4 is exported for test-only access to the bounded-retry path.
    ;; Production code MUST call /3, which seeds the retry budget at 3.
    ;; Direct calls to /4 with `attempts=0` are useful for exhaustion
    ;; tests; nothing else should pass attempts directly.
    (claim-idempotency-key 4)
    (lookup-idempotency-key 1)
    ;; SPEC-011: atomic claim+append. The async cast variants of
    ;; append-ask combined with direct ETS access to the idempotency
    ;; index produce an orphan-claim window (claim succeeds, then
    ;; dispatcher crashes before the cast lands → index has an entry
    ;; pointing to a receipt the storage process never wrote). This
    ;; synchronous variant performs both writes inside the storage
    ;; gen_server, so they share lifecycle: storage crash drops both
    ;; tables together (clean state); dispatcher crash mid-call cannot
    ;; partially apply the writes because they're already finalised by
    ;; the time the dispatcher's gen_server:call returns.
    (claim-and-append-ask 7))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-messages)
(defun IDEM-TABLE () 'cbcl-idempotency-index)

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-storage) (MODULE) '() '()))

;; append-ask/5 preserves the pre-SPEC-011 signature for any back-compat
;; callsite that hasn't migrated. Currently no callers in src/test, but
;; left exported because removing the export is a breaking change to
;; downstream consumers (cbcl-rs producer SDK, etc.) we can't audit
;; from here.
(defun append-ask (receipt-id seq message bytes principal)
  (append-ask receipt-id seq message bytes principal 'undefined 'undefined))

;; append-ask/6 kept for callers that thread idempotency-key but not
;; dispatched-to (currently the meta paths in cbcl-dispatcher, which
;; pass 'undefined for the idempotency key by design — meta requests
;; bypass dedup per SPEC-011 v0.2.0 #Scope).
(defun append-ask (receipt-id seq message bytes principal idempotency-key)
  (append-ask receipt-id seq message bytes principal
               idempotency-key 'undefined))

;; append-ask/7 is the canonical entry point. dispatched-to is the
;; agent-id the dispatcher chose; 'undefined for meta paths.
(defun append-ask (receipt-id seq message bytes principal
                   idempotency-key dispatched-to)
  (gen_server:cast 'cbcl-storage
    (tuple 'append receipt-id seq 'ask message bytes principal
           idempotency-key dispatched-to)))

(defun append-tell (message bytes)
  (let ((receipt-id (extract-receipt-id message)))
    (gen_server:cast 'cbcl-storage
      (tuple 'append receipt-id 'auto 'tell message bytes 'undefined
             'undefined 'undefined))))

(defun append-terminal (kind message bytes)
  (let ((receipt-id (extract-receipt-id message)))
    (gen_server:cast 'cbcl-storage
      (tuple 'append receipt-id 'auto kind message bytes 'undefined
             'undefined 'undefined))))

(defun get-receipt (receipt-id)
  (gen_server:call 'cbcl-storage (tuple 'get receipt-id)))

;; Atomically claim an idempotency key for a (receipt-id, principal) pair.
;; Returns:
;;   {ok, claimed}                      — key was free; this caller owns it
;;   {conflict, existing-receipt-id, existing-principal}
;;                                      — key was already taken; caller must
;;                                        decide between same-principal replay
;;                                        and cross-principal 409
;;
;; The atomicity contract relies on ets:insert_new/2: under N concurrent
;; calls with the same key, exactly one succeeds (`true`) and the others
;; immediately fail (`false`). The losers re-lookup to retrieve the winner's
;; row. The index table is `public` so the dispatcher can call this directly
;; from its process — no extra gen_server hop on the hot path.
(defun claim-idempotency-key (key receipt-id principal)
  (claim-idempotency-key key receipt-id principal 3))

;; Bounded-retry variant of the claim. The deleted-row race (insert_new
;; returns false, but a concurrent deleter removed the row before we
;; could look it up) is defensive against future retention policies;
;; today nothing deletes from the index. The bound prevents starvation
;; under any future adversarial deletion path: 3 attempts then give up
;; with an explicit error rather than spinning indefinitely.
(defun claim-idempotency-key
  ((_key _receipt-id _principal 0)
   (tuple 'error 'claim-retry-exhausted))
  ((key receipt-id principal attempts)
   (case (ets:insert_new (IDEM-TABLE)
           (tuple key receipt-id principal))
     ('true (tuple 'ok 'claimed))
     ('false
      (case (ets:lookup (IDEM-TABLE) key)
        (()
         ;; Race: row was deleted between insert_new and lookup. Retry
         ;; with decremented budget.
         (claim-idempotency-key key receipt-id principal (- attempts 1)))
        ((cons row _)
         (tuple 'conflict (element 2 row) (element 3 row))))))))

;; Read-only lookup, used by the dispatcher for the replay-status check
;; on a known-existing key. Returns {ok, receipt-id, principal} or
;; {error, not-found}.
(defun lookup-idempotency-key (key)
  (case (ets:lookup (IDEM-TABLE) key)
    (()           (tuple 'error 'not-found))
    ((cons row _) (tuple 'ok (element 2 row) (element 3 row)))))

;; SPEC-011 atomic claim+receipt-insert. Performs both writes inside
;; the storage gen_server (synchronous gen_server:call) so that:
;;
;;   - On idempotent-key=undefined: equivalent to plain append-ask
;;     (the claim step is skipped; row is inserted; reply is `{ok, claimed}`).
;;   - On key claim success: both the idempotency-index entry AND the
;;     receipt row are persisted before the call returns. There is no
;;     window in which a producer retry could observe a claim pointing
;;     at a receipt the storage process never wrote.
;;   - On key claim failure with same/other principal: returns
;;     {conflict, ExistingReceiptId, ExistingPrincipal} WITHOUT writing
;;     a receipt row. The dispatcher's wrapper translates this into
;;     replay or cross-principal-conflict.
;;   - On bounded-retry exhaustion: returns {error, claim-retry-exhausted}
;;     WITHOUT writing a receipt row.
;;
;; Why synchronous: the previous cast-based append-ask combined with
;; ets:insert_new from the dispatcher process produced a defect window
;; (P1 finding from PR review): dispatcher crash between claim and
;; cast-processed left an orphan index entry pointing to a non-existent
;; receipt. The replay path then returned a phantom receipt with null
;; capability/dispatched_to and status="pending", never dispatching the
;; work. Pulling both writes into one storage call eliminates that
;; window — both ETS tables share the storage process's lifecycle.
(defun claim-and-append-ask (receipt-id seq message bytes principal
                              idempotency-key dispatched-to)
  (gen_server:call 'cbcl-storage
    (tuple 'claim-and-append receipt-id seq message bytes principal
           idempotency-key dispatched-to)))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  ;; `ordered_set` is load-bearing: cbcl-dispatcher's replay-status and
  ;; replay-capability assume ets:match_object returns rows in key-order
  ;; (i.e., by (receipt_id, seq) ascending) so find-ask-row reliably
  ;; returns row 0 first. Changing this to a different backing requires
  ;; updating those scanners or pre-sorting their inputs.
  (ets:new (TABLE)
    (list 'ordered_set 'protected 'named_table
          (tuple 'keypos 1)))
  ;; Idempotency index is `public` so the dispatcher can use
  ;; ets:insert_new/2 directly without serialising through this gen_server
  ;; on the hot ingress path. Atomicity is provided by ETS itself; the
  ;; storage gen_server owns the table for lifecycle/cleanup but does not
  ;; mediate every write.
  (ets:new (IDEM-TABLE)
    (list 'set 'public 'named_table
          (tuple 'keypos 1)
          (tuple 'read_concurrency 'true)
          (tuple 'write_concurrency 'true)))
  (tuple 'ok (map 'next-seq (map))))

(defun handle_call
  (((tuple 'get receipt-id) _from state)
   ;; The match pattern's arity now reflects the receipt-row schema:
   ;; {(receipt_id, seq), kind, bytes, timestamp, principal,
   ;;  idempotency_key, dispatched_to}.
   (let ((rows (ets:match_object (TABLE)
                 (tuple (tuple receipt-id '_) '_ '_ '_ '_ '_ '_))))
     (tuple 'reply (tuple 'ok rows) state)))
  (((tuple 'claim-and-append receipt-id seq message bytes principal
           idempotency-key dispatched-to)
    _from state0)
   ;; SPEC-011: atomic claim + receipt-row insert. The pair runs inside
   ;; the storage gen_server, so both ETS writes either complete or
   ;; share the gen_server's death (the tables die with it; on restart
   ;; both are recreated empty — no orphan state).
   ;;
   ;; Key-claim semantics:
   ;;   undefined          → skip claim; always insert the row
   ;;   bound to nothing   → claim succeeds; insert the row
   ;;   bound to (R, P)    → return {conflict, R, P}; DO NOT insert
   ;;   retry exhausted    → return {error, claim-retry-exhausted}; DO NOT insert
   (case (try-claim-in-handler idempotency-key receipt-id principal)
     ('ok
      (insert-receipt-row receipt-id seq message bytes principal
                          idempotency-key dispatched-to)
      (let ((new-state (advance-seq-counter receipt-id seq state0)))
        (tuple 'reply (tuple 'ok 'claimed) new-state)))
     ((tuple 'conflict existing-receipt existing-principal)
      (tuple 'reply
             (tuple 'conflict existing-receipt existing-principal)
             state0))
     ((tuple 'error 'claim-retry-exhausted)
      (tuple 'reply (tuple 'error 'claim-retry-exhausted) state0))))
  ((_ _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

;; Helper for the synchronous claim-and-append path. Mirrors the public
;; claim-idempotency-key/3 + /4 semantics but stays inside the storage
;; process. 'undefined keys short-circuit to ok without touching ETS.
(defun try-claim-in-handler
  (('undefined _receipt-id _principal) 'ok)
  ((key receipt-id principal)
   (case (claim-idempotency-key key receipt-id principal)
     ((tuple 'ok 'claimed)              'ok)
     ((tuple 'conflict r p)             (tuple 'conflict r p))
     ((tuple 'error 'claim-retry-exhausted)
      (tuple 'error 'claim-retry-exhausted)))))

;; Pure ETS insert + timestamp. Used by claim-and-append's success path;
;; mirrors what handle_cast's 'append clause does for cast callers.
(defun insert-receipt-row (receipt-id seq message bytes principal
                            idempotency-key dispatched-to)
  (ets:insert (TABLE)
    (tuple (tuple receipt-id seq)
           'ask
           bytes
           (erlang:system_time 'microsecond)
           principal
           idempotency-key
           dispatched-to))
  ;; Suppress unused-variable warning for message; the cast handler
  ;; doesn't use it either — the canonical bytes are the persisted form.
  message
  'ok)

(defun advance-seq-counter (receipt-id seq state0)
  (let* ((counters (maps:get 'next-seq state0 (map)))
         (next     (+ seq 1)))
    (maps:put 'next-seq (maps:put receipt-id next counters) state0)))

(defun handle_cast
  (((tuple 'append receipt-id seq kind message bytes principal
           idempotency-key dispatched-to)
    state0)
   (let* ((counters (maps:get 'next-seq state0 (map)))
          (actual-seq (case seq
                        ('auto (maps:get receipt-id counters 0))
                        (n     n)))
          (new-counters (maps:put receipt-id (+ actual-seq 1) counters)))
     (ets:insert (TABLE)
       (tuple (tuple receipt-id actual-seq)
              kind
              bytes
              (erlang:system_time 'microsecond)
              principal
              idempotency-key
              dispatched-to))
     (tuple 'noreply (maps:put 'next-seq new-counters state0))))
  ((_ state)
   (tuple 'noreply state)))

(defun handle_info (_ state) (tuple 'noreply state))
(defun terminate (_ _) 'ok)
(defun code_change (_ state _) (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun extract-receipt-id (message)
  (let ((params (maps:get 'params message (map))))
    (unwrap-string (maps:get #"thread" params #"unknown"))))

(defun unwrap-string
  (((tuple 'string b)) b)
  ((other) other))
