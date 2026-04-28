;;;; Effectful shell: ETS-backed sliding-window rate limiter.
;;;; Implements NFR-005.
;;;;
;;;; Three scopes:
;;;;   enroll_fail        -- per-agent  5/10 min → 15-min cooldown
;;;;   issue_mnemonic     -- per-admin  configurable (default 20/hr)
;;;;   system_enroll_fail -- system-wide 101/min → reject new WS upgrades
;;;;
;;;; check_and_bump(Scope, Key) ->
;;;;   ok | {error, rate_limited} | {error, {cooldown, UntilMs :: integer()}}

(defmodule cbcl-auth-shell-rate-limiter
  (behaviour gen_server)
  (export
    (start_link 0)
    (check_and_bump 2)
    (peek 2)
    (reset 2)
    (reset_all 0)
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
    (tuple 'local 'cbcl-auth-shell-rate-limiter)
    (MODULE) '() '()))

(defun check_and_bump (scope key)
  (gen_server:call 'cbcl-auth-shell-rate-limiter
                   (tuple 'check_and_bump scope key)))

;;; peek/2 — non-mutating gate. Returns whether a check_and_bump call
;;; right now would succeed, without changing the limiter state. Use
;;; this for prechecks where bumping a successful flow's counter is
;;; the wrong behaviour (e.g. in the WebSocket enrollment path, where
;;; a single happy enrollment uses 3 client frames).
(defun peek (scope key)
  (gen_server:call 'cbcl-auth-shell-rate-limiter
                   (tuple 'peek scope key)))

(defun reset (scope key)
  (gen_server:call 'cbcl-auth-shell-rate-limiter
                   (tuple 'reset scope key)))

(defun reset_all ()
  (gen_server:call 'cbcl-auth-shell-rate-limiter 'reset_all))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (ets:new 'cbcl_auth_rl '(named_table set public))
  (tuple 'ok (map)))

(defun handle_call (req _from state)
  (case req
    ((tuple 'check_and_bump scope key)
     (tuple 'reply (do-check-and-bump scope key) state))
    ((tuple 'peek scope key)
     (tuple 'reply (do-peek scope key) state))
    ((tuple 'reset scope key)
     (ets:delete 'cbcl_auth_rl (tuple scope key))
     (tuple 'reply 'ok state))
    ('reset_all
     (ets:delete_all_objects 'cbcl_auth_rl)
     (tuple 'reply 'ok state))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (_info state)
  (tuple 'noreply state))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Internals
;;; -----------------------------------------------------------------------

(defun scope-config (scope)
  (case scope
    ('enroll_fail
     (map 'window_ms 600000 'limit 5 'cooldown_ms 900000))
    ('issue_mnemonic
     (let ((lim (application:get_env 'cbcl_router
                                     'issue_mnemonic_rate_limit
                                     20)))
       (map 'window_ms 3600000 'limit lim 'cooldown_ms 0)))
    ('system_enroll_fail
     (map 'window_ms 60000 'limit 101 'cooldown_ms 0))))

(defun lookup-entry (ets-key)
  (case (ets:lookup 'cbcl_auth_rl ets-key)
    ((list (tuple _ ts cu)) (tuple ts cu))
    (_ (tuple '() 0))))

(defun do-check-and-bump (scope key)
  (let* ((cfg           (scope-config scope))
         (window-ms     (maps:get 'window_ms cfg))
         (limit         (maps:get 'limit cfg))
         (cooldown-ms   (maps:get 'cooldown_ms cfg))
         (now           (cbcl-auth-shell-clock:now-ms))
         (ets-key       (tuple scope key)))
    (let (((tuple ts-list cooldown-until) (lookup-entry ets-key)))
      (cond
        ((> cooldown-until now)
         (tuple 'error (tuple 'cooldown cooldown-until)))
        ('true
         (let* ((cutoff  (- now window-ms))
                (pruned  (lists:filter
                           (lambda (t) (>= t cutoff))
                           ts-list))
                (count   (length pruned)))
           (cond
             ((>= count limit)
              (if (> cooldown-ms 0)
                (let ((until (+ now cooldown-ms)))
                  (ets:insert 'cbcl_auth_rl
                              (tuple ets-key pruned until))
                  (tuple 'error (tuple 'cooldown until)))
                (tuple 'error 'rate_limited)))
             ('true
              (progn
                (ets:insert 'cbcl_auth_rl
                            (tuple ets-key (cons now pruned) 0))
                'ok)))))))))

;;; do-peek/2 — same decision as do-check-and-bump but without the
;;; ets:insert side-effect. Returns 'ok if the next bump would succeed
;;; or {error, ...} if it would be rejected.
(defun do-peek (scope key)
  (let* ((cfg         (scope-config scope))
         (window-ms   (maps:get 'window_ms cfg))
         (limit       (maps:get 'limit cfg))
         (cooldown-ms (maps:get 'cooldown_ms cfg))
         (now         (cbcl-auth-shell-clock:now-ms))
         (ets-key     (tuple scope key)))
    (let (((tuple ts-list cooldown-until) (lookup-entry ets-key)))
      (cond
        ((> cooldown-until now)
         (tuple 'error (tuple 'cooldown cooldown-until)))
        ('true
         (let* ((cutoff (- now window-ms))
                (count  (length (lists:filter
                                  (lambda (t) (>= t cutoff))
                                  ts-list))))
           (cond
             ((>= count limit)
              (if (> cooldown-ms 0)
                (tuple 'error (tuple 'cooldown (+ now cooldown-ms)))
                (tuple 'error 'rate_limited)))
             ('true 'ok))))))))
