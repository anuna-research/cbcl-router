;;;; Effectful shell: reads current system time.
;;;; Isolated here so crypto_core modules remain pure and deterministic.
;;;;
;;;; now_unix() -> integer()   -- seconds since Unix epoch
;;;; now_ms()   -> integer()   -- milliseconds since Unix epoch

(defmodule cbcl-auth-shell-clock
  (export
    (now-unix 0)
    (now-ms 0)))

(defun now-unix ()
  ;; TODO: implement via erlang:system_time(second)
  (error 'not_implemented))

(defun now-ms ()
  ;; TODO: implement via erlang:system_time(millisecond)
  (error 'not_implemented))
