;;;; Effectful shell: issues and consumes Ed25519 auth challenges (CON-005; REQ-008).
;;;; ETS-backed with 60 s TTL; each challenge is single-use.
;;;;
;;;; issue(AgentId) ->
;;;;   {ok, #{challenge_id => binary(16), nonce => binary(32)}}
;;;;
;;;; consume(ChallengeId) ->
;;;;   {ok, #{agent_id => term(), nonce => binary(32)}}
;;;;   | {error, not_found}
;;;;   | {error, challenge_expired}
;;;;
;;;; ETS table cbcl_auth_challenges: {ChallengeId, AgentId, Nonce, ExpiresAtMs}
;;;; A periodic sweeper purges stale rows; consume enforces expiry
;;;; transactionally inside the gen_server serialisation barrier.

(defmodule cbcl-auth-shell-challenge-store
  (behaviour gen_server)
  (export
    (start_link 0)
    (issue 1)
    (consume 1)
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
    (tuple 'local 'cbcl-auth-shell-challenge-store)
    (MODULE) '() '()))

(defun issue (agent-id)
  (gen_server:call 'cbcl-auth-shell-challenge-store
                   (tuple 'issue agent-id)))

(defun consume (challenge-id)
  (gen_server:call 'cbcl-auth-shell-challenge-store
                   (tuple 'consume challenge-id)))

;;; flush/0 — test helper: empties the store
(defun flush ()
  (gen_server:call 'cbcl-auth-shell-challenge-store 'flush))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (ets:new 'cbcl_auth_challenges '(named_table set public))
  (erlang:send_after 30000 (self) 'sweep)
  (tuple 'ok (map)))

(defun handle_call (req _from state)
  (case req
    ((tuple 'issue agent-id)
     (tuple 'reply (do-issue agent-id) state))
    ((tuple 'consume challenge-id)
     (tuple 'reply (do-consume challenge-id) state))
    ('flush
     (ets:delete_all_objects 'cbcl_auth_challenges)
     (tuple 'reply 'ok state))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (info state)
  (case info
    ('sweep
     (do-sweep)
     (erlang:send_after 30000 (self) 'sweep)
     (tuple 'noreply state))
    (_
     (tuple 'noreply state))))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Internals
;;; -----------------------------------------------------------------------

(defun gen-uuid-v4 ()
  ;; RFC 4122 §4.4: byte 6 encodes version=4 (0100xxxx),
  ;; byte 8 encodes variant=10 (10xxxxxx).
  (let* ((raw (cbcl-auth-shell-entropy:generate 16))
         (b6  (bor (band (binary:at raw 6) #x0f) #x40))
         (b8  (bor (band (binary:at raw 8) #x3f) #x80)))
    (erlang:iolist_to_binary
      (list (binary:part raw 0 6)
            (list b6)
            (binary:part raw 7 1)
            (list b8)
            (binary:part raw 9 7)))))

(defun do-issue (agent-id)
  (let* ((challenge-id (gen-uuid-v4))
         (nonce        (cbcl-auth-shell-entropy:generate 32))
         (expires-at   (+ (cbcl-auth-shell-clock:now-ms) 60000)))
    (ets:insert 'cbcl_auth_challenges
                (tuple challenge-id agent-id nonce expires-at))
    (tuple 'ok (map 'challenge_id   challenge-id
                    'nonce          nonce
                    'expires_at_ms  expires-at))))

(defun do-consume (challenge-id)
  ;; Delete atomically (single-use), then check expiry.
  (case (ets:lookup 'cbcl_auth_challenges challenge-id)
    ((list (tuple _ agent-id nonce expires-at))
     (progn
       (ets:delete 'cbcl_auth_challenges challenge-id)
       (if (> (cbcl-auth-shell-clock:now-ms) expires-at)
         (tuple 'error 'challenge_expired)
         (tuple 'ok (map 'agent_id agent-id 'nonce nonce)))))
    (_
     (tuple 'error 'not_found))))

(defun do-sweep ()
  (let ((now (cbcl-auth-shell-clock:now-ms)))
    (lists:foreach
      (lambda (entry)
        (case entry
          ((tuple cid _ _ exp)
           (if (< exp now)
             (ets:delete 'cbcl_auth_challenges cid)
             'ok))))
      (ets:tab2list 'cbcl_auth_challenges))))
