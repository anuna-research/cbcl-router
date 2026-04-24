;;;; Effectful shell: appends entries to the durable tamper-evident audit log.
;;;; Each entry is chained via HMAC computed in cbcl-crypto-audit-mac.
;;;;
;;;; append(EventType, Payload) -> {ok, MAC :: binary(32)} | {error, Reason}
;;;; read(Limit)                -> {ok, [Entry]} | {error, Reason}

(defmodule cbcl-auth-shell-audit-log
  (export
    (append 2)
    (read 1)))

(defun append (_event-type _payload)
  ;; TODO: implement
  (error 'not_implemented))

(defun read (_limit)
  ;; TODO: implement
  (error 'not_implemented))
