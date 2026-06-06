;;;; cbcl-nonce-store: single-use nonce store for HTTP-ingress replay defence
;;;; (SPEC-012 REQ-006/CON-005). A gen_server owns a protected ETS table so
;;;; claim/1 is atomic (serialised) — concurrent ingress requests can't both
;;;; claim the same nonce. Entries older than the TTL (which should match the
;;;; RFC 9421 created/expires accept window) are swept, bounding memory and
;;;; allowing reuse only well after the signature would have expired anyway.

(defmodule cbcl-nonce-store
  (behaviour gen_server)
  (export
    (start_link 0)
    (claim 1)
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-nonce-store)

(defun start_link ()
  (gen_server:start_link (tuple 'local (MODULE)) (MODULE) '() '()))

;; claim(Key) -> 'ok (first sighting, recorded) | 'replay (seen within the TTL)
(defun claim (key)
  (gen_server:call (MODULE) (tuple 'claim key)))

(defun init (_args)
  (let ((ttl      (application:get_env 'cbcl_router 'nonce_ttl_ms 300000))
        (interval (application:get_env 'cbcl_router 'nonce_sweep_ms 60000)))
    (ets:new (TABLE) (list 'set 'protected 'named_table (tuple 'keypos 1)))
    (erlang:send_after interval (self) 'sweep)
    (tuple 'ok (map 'ttl ttl 'interval interval))))

(defun handle_call
  (((tuple 'claim key) _from state)
   (let ((now (now-ms))
         (ttl (maps:get 'ttl state)))
     (case (ets:lookup (TABLE) key)
       (()
        (ets:insert (TABLE) (tuple key now))
        (tuple 'reply 'ok state))
       ((cons (tuple _k ts) _)
        (if (< (- now ts) ttl)
          (tuple 'reply 'replay state)
          (progn (ets:insert (TABLE) (tuple key now))
                 (tuple 'reply 'ok state)))))))
  ((_req _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

(defun handle_info
  (('sweep state)
   (sweep (maps:get 'ttl state))
   (erlang:send_after (maps:get 'interval state) (self) 'sweep)
   (tuple 'noreply state))
  ((_info state)
   (tuple 'noreply state)))

(defun sweep (ttl)
  (let ((cutoff (- (now-ms) ttl)))
    (ets:select_delete (TABLE)
      (list (tuple (tuple '$1 '$2) (list (tuple '< '$2 cutoff)) (list 'true))))))

(defun now-ms () (erlang:monotonic_time 'millisecond))

(defun handle_cast (_msg state) (tuple 'noreply state))
(defun terminate (_reason _state) 'ok)
(defun code_change (_old state _extra) (tuple 'ok state))
