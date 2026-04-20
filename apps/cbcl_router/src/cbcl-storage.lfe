;;;; Storage gen_server — append-only receipt log.
;;;;
;;;; Current shape: ETS-backed, in-memory only. Lost on restart. This
;;;; is the skeleton — real implementation will swap to Mnesia (for
;;;; BEAM-native distributed storage) or esqlite3 (for sqlite parity
;;;; with cbcl-router Rust).
;;;;
;;;; Table shape: {(receipt_id, seq), kind, bytes, timestamp, sender}
;;;; kind ∈ {ask, tell, reply, error}

(defmodule cbcl-storage
  (behaviour gen_server)
  (export
    (start_link 0)
    (append-ask 5)
    (append-tell 1)
    (append-terminal 2)
    (get-receipt 1))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-messages)

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-storage) (MODULE) '() '()))

(defun append-ask (receipt-id seq message bytes principal)
  (gen_server:cast 'cbcl-storage
    (tuple 'append receipt-id seq 'ask message bytes principal)))

(defun append-tell (message)
  (let ((receipt-id (extract-receipt-id message))
        (seq        'auto))
    (gen_server:cast 'cbcl-storage
      (tuple 'append receipt-id seq 'tell message (maps:get 'raw-bytes message #"") 'undefined))))

(defun append-terminal (kind message)
  (let ((receipt-id (extract-receipt-id message))
        (seq        'auto))
    (gen_server:cast 'cbcl-storage
      (tuple 'append receipt-id seq kind message (maps:get 'raw-bytes message #"") 'undefined))))

(defun get-receipt (receipt-id)
  (gen_server:call 'cbcl-storage (tuple 'get receipt-id)))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  (ets:new (TABLE)
    (list 'ordered_set 'protected 'named_table
          (tuple 'keypos 1)))
  (tuple 'ok (map 'next-seq (map))))

(defun handle_call
  (((tuple 'get receipt-id) _from state)
   (let ((rows (ets:match_object (TABLE)
                 (tuple (tuple receipt-id '_) '_ '_ '_ '_))))
     (tuple 'reply (tuple 'ok rows) state)))
  ((_ _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

(defun handle_cast
  (((tuple 'append receipt-id seq kind message bytes principal) state0)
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
              principal))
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
