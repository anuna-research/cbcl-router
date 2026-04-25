;;;; Effectful shell: server_secret lifecycle (REQ-014).
;;;;
;;;; On first start (no persisted file): generate 32 CSPRNG bytes, write to
;;;; the configured store path with 0600 permissions, then derive subkeys.
;;;; On restart (file present): load the 32-byte secret and re-derive subkeys.
;;;; If the secret cannot be loaded (wrong size, I/O error): refuse to start.
;;;;
;;;; After init the raw server_secret is not retained in state.
;;;; Only the derived subkeys (k_mnemonic, k_audit) remain in memory.
;;;;
;;;; Default path: priv/server-secret.bin (override via app env server_secret_path).
;;;;
;;;; k-mnemonic() -> binary(32)
;;;; k-audit()    -> binary(32)

(defmodule cbcl-auth-shell-server-secret
  (behaviour gen_server)
  (export
    (start_link 0)
    (k-mnemonic 0)
    (k-audit 0)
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
    (tuple 'local 'cbcl-auth-shell-server-secret)
    (MODULE) '() '()))

(defun k-mnemonic ()
  (gen_server:call 'cbcl-auth-shell-server-secret 'k-mnemonic))

(defun k-audit ()
  (gen_server:call 'cbcl-auth-shell-server-secret 'k-audit))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (let ((path (secret-path)))
    (case (load-or-generate path)
      ((tuple 'ok secret)
       (let* ((km    (cbcl-crypto-subkeys:derive-mnemonic-key secret))
              (ka    (cbcl-crypto-subkeys:derive-audit-key secret))
              (state (map 'k_mnemonic km 'k_audit ka)))
         ;; server_secret is not stored in state — only the derived subkeys remain
         (tuple 'ok state)))
      ((tuple 'error reason)
       (logger:error "server_secret could not be loaded from ~s: ~p" (list path reason))
       (tuple 'stop (tuple 'server_secret_load_error reason))))))

(defun handle_call (req _from state)
  (case req
    ('k-mnemonic
     (tuple 'reply (maps:get 'k_mnemonic state) state))
    ('k-audit
     (tuple 'reply (maps:get 'k_audit state) state))))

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

(defun secret-path ()
  (case (application:get_env 'cbcl_router 'server_secret_path)
    ((tuple 'ok path) path)
    ('undefined
     (filename:join (code:priv_dir 'cbcl_router) "server-secret.bin"))))

(defun load-or-generate (path)
  (case (file:read_file path)
    ((tuple 'ok secret)
     (if (=:= (byte_size secret) 32)
       (tuple 'ok secret)
       (tuple 'error 'invalid_size)))
    ((tuple 'error 'enoent)
     ;; First start: generate a fresh secret and persist it.
     (let ((secret (cbcl-auth-shell-entropy:generate 32)))
       (persist-secret path secret)))
    ((tuple 'error reason)
     (tuple 'error reason))))

(defun persist-secret (path secret)
  (case (filelib:ensure_dir path)
    ('ok
     (case (file:write_file path secret)
       ('ok
        (case (file:change_mode path 384)  ; 0600 octal: owner rw, no group/world
          ('ok (tuple 'ok secret))
          ((tuple 'error reason) (tuple 'error reason))))
       ((tuple 'error reason)
        (tuple 'error reason))))
    ((tuple 'error reason)
     (tuple 'error reason))))
