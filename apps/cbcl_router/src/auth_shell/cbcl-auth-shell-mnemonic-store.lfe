;;;; Effectful shell: pending-enrollment Mnesia table access (CON-002; REQ-002..004, REQ-011).
;;;; Stores HMAC identities of issued enrollment phrases; CAS on consume.
;;;;
;;;; Mnesia table cbcl_mnemonic_store, keyed by mnemonic_hmac:
;;;;   {cbcl_mnemonic_store, mnemonic_hmac, agent_id, status,
;;;;                         issued_at, expires_at, issuer_admin_id}
;;;; status ∈ {pending, consumed, revoked}
;;;;
;;;; issue(AgentId, TTL, Opts)  -> {ok, Mnemonic :: [string()]} | {error, Reason}
;;;; validate(AgentId, Phrase)  -> {ok, pending} | {error, Reason}
;;;; consume(AgentId, Phrase)   -> {ok, consumed} | {error, Reason}
;;;; revoke(AgentId)            -> ok | {error, Reason}

(defmodule cbcl-auth-shell-mnemonic-store
  (behaviour gen_server)
  (export
    (start_link 0)
    (issue 3)
    (validate 2)
    (consume 2)
    (revoke 1)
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
    (tuple 'local 'cbcl-auth-shell-mnemonic-store)
    (MODULE) '() '()))

(defun issue (agent-id ttl opts)
  (gen_server:call 'cbcl-auth-shell-mnemonic-store
                   (tuple 'issue agent-id ttl opts)))

;;; validate/2 reads directly from Mnesia — no gen_server bottleneck.
(defun validate (agent-id phrase)
  (do-validate agent-id phrase))

;;; consume/2 runs a Mnesia CAS transaction directly so concurrent
;;; callers compete at the Mnesia level: only the first winner sees
;;; {ok, consumed}; all others see {error, mnemonic_consumed}.
(defun consume (agent-id phrase)
  (do-consume agent-id phrase))

(defun revoke (agent-id)
  (gen_server:call 'cbcl-auth-shell-mnemonic-store
                   (tuple 'revoke agent-id)))

;;; flush/0 — test helper: clears all mnemonic entries
(defun flush ()
  (gen_server:call 'cbcl-auth-shell-mnemonic-store 'flush))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (mnesia:start)
  (ensure-table)
  (tuple 'ok (map)))

(defun handle_call (req _from state)
  (case req
    ((tuple 'issue agent-id ttl opts)
     (tuple 'reply (do-issue agent-id ttl opts) state))
    ((tuple 'revoke agent-id)
     (tuple 'reply (do-revoke agent-id) state))
    ('flush
     (mnesia:clear_table 'cbcl_mnemonic_store)
     (tuple 'reply 'ok state))))

(defun handle_cast (_msg state)
  (tuple 'noreply state))

(defun handle_info (_info state)
  (tuple 'noreply state))

(defun terminate (_reason _state) 'ok)

(defun code_change (_old-vsn state _extra)
  (tuple 'ok state))

;;; -----------------------------------------------------------------------
;;; Internals: table
;;; -----------------------------------------------------------------------

(defun ensure-table ()
  (case (mnesia:create_table 'cbcl_mnemonic_store
          (list (tuple 'attributes
                       '(mnemonic_hmac agent_id status
                         issued_at expires_at issuer_admin_id))
                (tuple 'ram_copies (list (node)))))
    ((tuple 'atomic 'ok) 'ok)
    ((tuple 'aborted (tuple 'already_exists _)) 'ok)))

;;; -----------------------------------------------------------------------
;;; Internals: helpers
;;; -----------------------------------------------------------------------

;;; Three 11-bit BIP39 indices from 6 random bytes.
;;; 65536 = 32 * 2048 so masking to 11 bits (2047 = 0x7FF) is unbiased.
(defun gen-phrase ()
  (let* ((raw (cbcl-auth-shell-entropy:generate 6))
         (i1  (band (binary:decode_unsigned (binary:part raw 0 2) 'big) 2047))
         (i2  (band (binary:decode_unsigned (binary:part raw 2 2) 'big) 2047))
         (i3  (band (binary:decode_unsigned (binary:part raw 4 2) 'big) 2047)))
    (cbcl-crypto-bip39:encode (tuple i1 i2 i3))))

(defun phrase-to-binary (phrase)
  (erlang:iolist_to_binary (lists:join " " phrase)))

(defun compute-hmac (phrase)
  (cbcl-crypto-mnemonic-hmac:compute
    (cbcl-auth-shell-server-secret:k-mnemonic)
    (phrase-to-binary phrase)))

;;; -----------------------------------------------------------------------
;;; Internals: issue
;;; -----------------------------------------------------------------------

(defun do-issue (agent-id ttl opts)
  (let* ((phrase          (gen-phrase))
         (hmac            (compute-hmac phrase))
         (now             (cbcl-auth-shell-clock:now-unix))
         (expires-at      (+ now ttl))
         (issuer-admin-id (maps:get 'issuer_admin_id opts 'undefined))
         (result
           (mnesia:transaction
             (lambda ()
               (mnesia:write
                 (tuple 'cbcl_mnemonic_store
                        hmac agent-id 'pending now expires-at issuer-admin-id))
               (tuple 'ok phrase)))))
    (case result
      ((tuple 'atomic (tuple 'ok p))
       (do-audit 'mnemonic_issued
                 (map 'agent_id        agent-id
                      'issued_at       now
                      'expires_at      expires-at
                      'issuer_admin_id issuer-admin-id))
       (tuple 'ok p))
      ((tuple 'aborted reason)
       (tuple 'error reason)))))

;;; -----------------------------------------------------------------------
;;; Internals: validate
;;; -----------------------------------------------------------------------

(defun do-validate (agent-id phrase)
  (let* ((hmac (compute-hmac phrase))
         (now  (cbcl-auth-shell-clock:now-unix)))
    (case (mnesia:dirty_read 'cbcl_mnemonic_store hmac)
      ('()
       (tuple 'error 'mnemonic_not_found))
      ((list (tuple 'cbcl_mnemonic_store _ stored-agent-id status _ expires-at _))
       (cond
         ((not (=:= stored-agent-id agent-id))
          (tuple 'error 'mnemonic_not_found))
         ((> now expires-at)
          (tuple 'error 'mnemonic_expired))
         ((=:= status 'pending)
          (tuple 'ok 'pending))
         ('true
          (tuple 'error (tuple 'invalid_status status))))))))

;;; -----------------------------------------------------------------------
;;; Internals: consume (CAS)
;;; -----------------------------------------------------------------------

(defun do-consume (agent-id phrase)
  (let* ((hmac (compute-hmac phrase))
         (now  (cbcl-auth-shell-clock:now-unix))
         (result
           (mnesia:transaction
             (lambda ()
               (case (mnesia:read 'cbcl_mnemonic_store hmac)
                 ('()
                  (mnesia:abort 'mnemonic_not_found))
                 ((list (tuple 'cbcl_mnemonic_store _ stored-agent-id status ia expires-at iai))
                  (cond
                    ((not (=:= stored-agent-id agent-id))
                     (mnesia:abort 'mnemonic_not_found))
                    ((> now expires-at)
                     (mnesia:abort 'mnemonic_expired))
                    ((=:= status 'consumed)
                     (mnesia:abort 'mnemonic_consumed))
                    ((=:= status 'revoked)
                     (mnesia:abort 'mnemonic_revoked))
                    ('true
                     (mnesia:write
                       (tuple 'cbcl_mnemonic_store
                              hmac stored-agent-id 'consumed ia expires-at iai))
                     (tuple 'ok 'consumed)))))))))
    (case result
      ((tuple 'atomic (tuple 'ok 'consumed))
       (do-audit 'mnemonic_consumed (map 'agent_id agent-id))
       (tuple 'ok 'consumed))
      ((tuple 'aborted 'mnemonic_not_found)
       (tuple 'error 'mnemonic_not_found))
      ((tuple 'aborted 'mnemonic_consumed)
       (tuple 'error 'mnemonic_consumed))
      ((tuple 'aborted 'mnemonic_revoked)
       (tuple 'error 'mnemonic_revoked))
      ((tuple 'aborted 'mnemonic_expired)
       (tuple 'error 'mnemonic_expired))
      ((tuple 'aborted reason)
       (tuple 'error reason)))))

;;; -----------------------------------------------------------------------
;;; Internals: revoke
;;; -----------------------------------------------------------------------

(defun do-revoke (agent-id)
  (let ((result
          (mnesia:transaction
            (lambda ()
              (let ((pending
                      (mnesia:match_object
                        (tuple 'cbcl_mnemonic_store '_ agent-id 'pending '_ '_ '_))))
                (lists:foreach
                  (lambda (rec) (mnesia:write (setelement 4 rec 'revoked)))
                  pending)
                'ok)))))
    (case result
      ((tuple 'atomic 'ok)
       (do-audit 'mnemonic_revoked (map 'agent_id agent-id))
       'ok)
      ((tuple 'aborted reason)
       (tuple 'error reason)))))

;;; -----------------------------------------------------------------------
;;; Internals: audit
;;; -----------------------------------------------------------------------

;;; Best-effort audit: failures are swallowed so the store remains usable
;;; while the audit-log is not yet started. Every mutation audits before returning.
(defun do-audit (event-type payload)
  (try
    (cbcl-auth-shell-audit-log:append event-type payload)
  (catch
    ((tuple _ _ _) 'ok))))
