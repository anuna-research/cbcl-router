;;;; Effectful shell: Cowboy HTTP handler for enrollment and auth endpoints.
;;;; POST /agents/enroll  -> runs enrollment flow
;;;; POST /agents/auth    -> issues or verifies challenge

(defmodule cbcl-auth-shell-http-handler
  (export
    (init 2)
    (handle 2)
    (terminate 3)))

(defun init (_req _opts)
  ;; TODO: implement Cowboy handler init
  (error 'not_implemented))

(defun handle (_req _state)
  ;; TODO: implement request dispatch
  (error 'not_implemented))

(defun terminate (_reason _req _state)
  'ok)
