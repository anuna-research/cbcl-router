;;;; cbcl-readdress: canonical re-addressing of a routed ask (SPEC-012 REQ-004,
;;;; ADR-006(e)). A routing hub selects an agent and delivers the ask
;;;; re-addressed to it. We mint a FRESH canonical frame from the parsed
;;;; components — never byte-edit the producer's submitted/signed bytes — and
;;;; thread the receipt so the agent echoes it and the hub correlates the reply.
;;;;
;;;; readdress(Message, NewRecipient, ReceiptId) -> {ok, Bytes} | {error, Reason}
;;;;   Message :: parsed dialect-message or simple-message
;;;;   NewRecipient :: binary (sigil-stripped agent handle)

(defmodule cbcl-readdress
  (export
    (readdress 4)))

;; readdress(Message, NewRecipient, ReceiptId, Fence) — Fence is the lease
;; fencing token (REQ-007); the agent echoes :thread and :fence in its reply so
;; the hub correlates and rejects stale-fence replies after a redispatch.
(defun readdress (message new-recipient receipt-id fence)
  (case (maps:get 'kind message 'unknown)
    ('dialect-message
     (case (mint-simple (maps:get 'message message) new-recipient receipt-id fence)
       ((tuple 'ok inner)
        (tuple 'ok (iolist_to_binary
                     (list #"(lang " (maps:get 'dialect message) #" " inner #")"))))
       (err err)))
    ('simple-message
     (mint-simple message new-recipient receipt-id fence))
    (_ (tuple 'error 'unroutable))))

;; (<perf> @<recipient> [<content>] [:k v ...] :thread "<receipt>" :fence <n>)
(defun mint-simple (msg recipient receipt-id fence)
  (let* ((perf    (maps:get 'performative msg 'undefined))
         (content (maps:get 'content msg 'undefined))
         (params  (maps:put #"fence" (tuple 'integer fence)
                            (maps:put #"thread" (tuple 'string receipt-id)
                                      (maps:get 'params msg (map))))))
    (case perf
      ('undefined (tuple 'error 'no-performative))
      (_ (tuple 'ok
                (iolist_to_binary
                  (list #"(" perf #" @" recipient
                        (render-content content)
                        (render-params params)
                        #")")))))))

(defun render-content
  (('undefined) #"")
  ((c)          (iolist_to_binary (list #" " (cbcl-sexpr-render:render c)))))

;; params rendered in sorted key order for deterministic canonical output
(defun render-params (params)
  (iolist_to_binary
    (lists:map
      (lambda (kv)
        (list #" :" (element 1 kv) #" " (cbcl-sexpr-render:render (element 2 kv))))
      (lists:keysort 1 (maps:to_list params)))))
