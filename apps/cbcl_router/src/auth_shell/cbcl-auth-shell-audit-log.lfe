;;;; Effectful shell: durable, tamper-evident audit log (REQ-012).
;;;;
;;;; HMAC chain: entry_mac = HMAC(k_audit, prev_entry_mac || entry_bytes).
;;;; Canonical entry bytes (stable across restarts):
;;;;   <<Seq:64/big, Ts:64/big,
;;;;     EvtLen:16/big, EventType:EvtLen/binary,
;;;;     FieldsLen:32/big, Fields:FieldsLen/binary>>
;;;; where Fields = term_to_binary(canonicalize(fields), [{minor_version,2}]).
;;;; Maps in fields are sorted by key before encoding for determinism.
;;;;
;;;; On-disk record layout per entry:
;;;;   <<EntryLen:32/big, EntryBytes:EntryLen/binary, MAC:32/binary>>
;;;;
;;;; Every append fsyncs before returning. On startup, the log is replayed
;;;; to recover (seq, prev_mac) for chain continuity.
;;;;
;;;; Default path: priv/audit-log.bin (override via app env audit_log_path).
;;;;
;;;; start_link()              -> {ok, Pid} | {error, Reason}
;;;; append(EventType, Fields) -> {ok, MAC :: binary(32)} | {error, Reason}
;;;; read(Limit)               -> {ok, [Entry]}           | {error, Reason}
;;;; verify_chain()            -> {ok, LastMAC}           | {error, {tamper_at, Seq}}

(defmodule cbcl-auth-shell-audit-log
  (behaviour gen_server)
  (export
    (start_link 0)
    (append 2)
    (read 1)
    (verify_chain 0)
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
    (tuple 'local 'cbcl-auth-shell-audit-log)
    (MODULE) '() '()))

(defun append (event-type fields)
  (gen_server:call 'cbcl-auth-shell-audit-log
                   (tuple 'append event-type fields)))

(defun read (limit)
  (gen_server:call 'cbcl-auth-shell-audit-log
                   (tuple 'read limit)))

(defun verify_chain ()
  (gen_server:call 'cbcl-auth-shell-audit-log 'verify_chain))

;;; flush/0 — test helper: truncates the log and resets chain state
(defun flush ()
  (gen_server:call 'cbcl-auth-shell-audit-log 'flush))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (let* ((path     (log-path))
         (k-audit  (cbcl-auth-shell-server-secret:k-audit))
         (zero-mac (binary:copy #"\x00" 32)))
    (filelib:ensure_dir path)
    (let (((tuple seq prev-mac valid-pos stop-reason) (replay path k-audit zero-mac)))
      (case (file:open path '(append write binary))
        ((tuple 'ok fd)
         ;; Remove any trailing torn write (partial record) left by a prior crash.
         ;; Do NOT truncate for tamper — preserve evidence for verify_chain.
         (let ((_ (case stop-reason
                    ('torn
                     (file:position fd (tuple 'bof valid-pos))
                     (file:truncate fd))
                    (_ 'ok))))
           (tuple 'ok (map 'path     path
                           'fd       fd
                           'k_audit  k-audit
                           'seq      seq
                           'prev_mac prev-mac))))
        ((tuple 'error reason)
         (tuple 'stop (tuple 'audit_log_open_error reason)))))))

(defun handle_call (req _from state)
  (case req
    ((tuple 'append event-type fields)
     (case (do-append event-type fields state)
       ((tuple 'ok mac new-state)
        (tuple 'reply (tuple 'ok mac) new-state))
       ((tuple 'error reason)
        (tuple 'reply (tuple 'error reason) state))))
    ((tuple 'read limit)
     (tuple 'reply (do-read (maps:get 'path state) limit) state))
    ('verify_chain
     (tuple 'reply
            (do-verify-chain (maps:get 'path state) (maps:get 'k_audit state))
            state))
    ('flush
     (let ((fd (maps:get 'fd state)))
       (file:position fd (tuple 'bof 0))
       (file:truncate fd)
       (tuple 'reply 'ok
              (maps:merge state
                (map 'seq 0 'prev_mac (binary:copy #"\x00" 32))))))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (_info state)
  (tuple 'noreply state))

(defun terminate (_reason state)
  (file:close (maps:get 'fd state))
  'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Internals: file path
;;; -----------------------------------------------------------------------

(defun log-path ()
  (case (application:get_env 'cbcl_router 'audit_log_path)
    ((tuple 'ok path) path)
    ('undefined
     (filename:join (code:priv_dir 'cbcl_router) "audit-log.bin"))))

;;; -----------------------------------------------------------------------
;;; Internals: startup replay
;;; -----------------------------------------------------------------------

;;; Walk the existing log to recover (next-seq, prev-mac, valid-pos) for chain continuity.
;;; Returns {Seq, PrevMac, ValidPos, Reason} where Reason is:
;;;   ok     — clean end of file
;;;   torn   — partial/truncated record at end (init will truncate it)
;;;   tamper — MAC-invalid complete record (leave in place; verify_chain detects it)
(defun replay (path k-audit zero-mac)
  (case (file:read_file path)
    ((tuple 'ok data)
     (scan-records data k-audit zero-mac 0 zero-mac 0))
    (_
     (tuple 0 zero-mac 0 'ok))))

(defun scan-records (data k-audit zero-mac seq prev-mac pos)
  (cond
    ((=:= (byte_size data) 0)
     (tuple seq prev-mac pos 'ok))
    ((< (byte_size data) 4)
     (tuple seq prev-mac pos 'torn))
    ('true
     (let* ((entrylen    (binary:decode_unsigned (binary:part data 0 4) 'big))
            (record-size (+ 4 entrylen 32)))
       (if (< (byte_size data) record-size)
         (tuple seq prev-mac pos 'torn)
         (let* ((entry-bytes  (binary:part data 4 entrylen))
                (stored-mac   (binary:part data (+ 4 entrylen) 32))
                (expected-mac (cbcl-crypto-audit-mac:compute k-audit prev-mac entry-bytes))
                (rest         (binary:part data record-size
                                (- (byte_size data) record-size))))
           (if (=:= stored-mac expected-mac)
             (scan-records rest k-audit zero-mac (+ seq 1) stored-mac (+ pos record-size))
             (tuple seq prev-mac pos 'tamper))))))))

;;; -----------------------------------------------------------------------
;;; Internals: append
;;; -----------------------------------------------------------------------

(defun do-append (event-type fields state)
  (let* ((seq      (maps:get 'seq state))
         (prev-mac (maps:get 'prev_mac state))
         (k-audit  (maps:get 'k_audit state))
         (fd       (maps:get 'fd state))
         (ts       (cbcl-auth-shell-clock:now-ms))
         (entry-bytes (serialise seq ts event-type fields))
         (mac         (cbcl-crypto-audit-mac:compute k-audit prev-mac entry-bytes))
         (entrylen    (byte_size entry-bytes))
         (record      (erlang:iolist_to_binary
                        (list (binary (entrylen (size 32) big unsigned integer))
                              entry-bytes
                              mac))))
    (case (file:write fd record)
      ('ok
       (case (file:sync fd)
         ('ok
          (tuple 'ok mac
                 (maps:merge state (map 'seq (+ seq 1) 'prev_mac mac))))
         ((tuple 'error reason)
          (tuple 'error reason))))
      ((tuple 'error reason)
       (tuple 'error reason)))))

;;; -----------------------------------------------------------------------
;;; Internals: serialise
;;; -----------------------------------------------------------------------

;;; Canonical, stable encoding of {seq, ts, event_type, fields}.
(defun serialise (seq ts event-type fields)
  (let* ((evt-bin    (atom_to_binary event-type 'utf8))
         (evtlen     (byte_size evt-bin))
         (fields-bin (erlang:term_to_binary (canonicalize fields)
                                            '(#(minor_version 2))))
         (fieldslen  (byte_size fields-bin)))
    (erlang:iolist_to_binary
      (list (binary (seq       (size 64) big unsigned integer))
            (binary (ts        (size 64) big unsigned integer))
            (binary (evtlen    (size 16) big unsigned integer))
            evt-bin
            (binary (fieldslen (size 32) big unsigned integer))
            fields-bin))))

;;; Convert maps to sorted proplists so term_to_binary output is deterministic.
(defun canonicalize (term)
  (cond
    ((is_map term)
     (lists:sort
       (lists:map
         (lambda (kv) (tuple (element 1 kv) (canonicalize (element 2 kv))))
         (maps:to_list term))))
    ((is_list term)
     (lists:map (lambda (x) (canonicalize x)) term))
    ('true term)))

;;; -----------------------------------------------------------------------
;;; Internals: read
;;; -----------------------------------------------------------------------

(defun do-read (path limit)
  (case (file:read_file path)
    ((tuple 'ok data)
     (tuple 'ok (collect-entries data limit '())))
    ((tuple 'error reason)
     (tuple 'error reason))))

(defun collect-entries (data remaining acc)
  (cond
    ((=:= remaining 0) (lists:reverse acc))
    ((< (byte_size data) 4) (lists:reverse acc))
    ('true
     (let* ((entrylen    (binary:decode_unsigned (binary:part data 0 4) 'big))
            (record-size (+ 4 entrylen 32)))
       (if (< (byte_size data) record-size)
         (lists:reverse acc)
         (let* ((entry-bytes (binary:part data 4 entrylen))
                (stored-mac  (binary:part data (+ 4 entrylen) 32))
                (entry       (deserialise entry-bytes stored-mac))
                (rest        (binary:part data record-size
                               (- (byte_size data) record-size))))
           (collect-entries rest (- remaining 1) (cons entry acc))))))))

(defun deserialise (entry-bytes mac)
  (let* ((seq     (binary:decode_unsigned (binary:part entry-bytes 0 8) 'big))
         (ts      (binary:decode_unsigned (binary:part entry-bytes 8 8) 'big))
         (evtlen  (binary:decode_unsigned (binary:part entry-bytes 16 2) 'big))
         (evt-bin (binary:part entry-bytes 18 evtlen))
         (ev      (binary_to_atom evt-bin 'utf8))
         (foff    (+ 18 evtlen))
         (flen    (binary:decode_unsigned (binary:part entry-bytes foff 4) 'big))
         (fbytes  (binary:part entry-bytes (+ foff 4) flen))
         (fields  (erlang:binary_to_term fbytes '(safe))))
    (map 'seq        seq
         'timestamp  ts
         'event_type ev
         'fields     fields
         'mac        mac)))

;;; -----------------------------------------------------------------------
;;; Internals: verify_chain
;;; -----------------------------------------------------------------------

(defun do-verify-chain (path k-audit)
  (case (file:read_file path)
    ((tuple 'ok data)
     (check-records data k-audit (binary:copy #"\x00" 32) 0))
    ((tuple 'error reason)
     (tuple 'error reason))))

(defun check-records (data k-audit prev-mac seq)
  (if (< (byte_size data) 4)
    (tuple 'ok prev-mac)
    (let* ((entrylen    (binary:decode_unsigned (binary:part data 0 4) 'big))
           (record-size (+ 4 entrylen 32)))
      (if (< (byte_size data) record-size)
        (tuple 'ok prev-mac)  ; truncated trailing record — treat as end of log
        (let* ((entry-bytes  (binary:part data 4 entrylen))
               (stored-mac   (binary:part data (+ 4 entrylen) 32))
               (expected-mac (cbcl-crypto-audit-mac:compute k-audit prev-mac entry-bytes))
               (rest         (binary:part data record-size
                               (- (byte_size data) record-size))))
          (if (=:= stored-mac expected-mac)
            (check-records rest k-audit stored-mac (+ seq 1))
            (tuple 'error (tuple 'tamper_at seq))))))))
