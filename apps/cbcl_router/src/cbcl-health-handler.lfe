;;;; Cowboy handler for /healthz and /readyz.

(defmodule cbcl-health-handler
  (export
    (init 2)))

(defun init (req state)
  (case state
    ('(healthz) (respond 200 #"{\"status\":\"ok\"}" req state))
    ('(readyz)  (respond (if (ready?) 200 503)
                         (if (ready?) #"{\"status\":\"ready\"}"
                                      #"{\"status\":\"not-ready\"}")
                         req state))))

(defun ready? ()
  ;; TODO: gate on JWKS first-fetch succeeded, migrations applied,
  ;; and any other readiness conditions.
  (is_pid (whereis 'cbcl-dispatcher)))

(defun respond (code body req state)
  (let ((req1 (cowboy_req:reply code
                (map #"content-type" #"application/json")
                body
                req)))
    (tuple 'ok req1 state)))
