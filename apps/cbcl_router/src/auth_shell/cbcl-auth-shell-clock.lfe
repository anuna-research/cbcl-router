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
  (erlang:system_time 'second))

(defun now-ms ()
  (erlang:system_time 'millisecond))
