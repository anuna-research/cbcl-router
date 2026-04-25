;;;; Effectful shell: router Ed25519 keypair lifecycle (REQ-015).
;;;;
;;;; On first start (no persisted file): generate 32 CSPRNG bytes as a seed,
;;;; derive the Ed25519 keypair via cbcl-crypto-ed25519:keygen/1, then persist
;;;; the 32-byte seed with 0600 permissions.
;;;; On restart (file present): load the 32-byte seed and re-derive the keypair.
;;;; If the seed cannot be loaded (wrong size, I/O error): refuse to start.
;;;;
;;;; After init the raw seed is not retained in state.
;;;; Only the derived keypair (public_key, private_key) remains in memory.
;;;;
;;;; Default path: priv/router-keypair.bin (override via app env router_keypair_path).
;;;;
;;;; public-key() -> binary(32)
;;;; sign(Message :: binary()) -> Signature :: binary(64)

(defmodule cbcl-auth-shell-router-keypair
  (behaviour gen_server)
  (export
    (start_link 0)
    (public-key 0)
    (sign 1)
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
    (tuple 'local 'cbcl-auth-shell-router-keypair)
    (MODULE) '() '()))

(defun public-key ()
  (gen_server:call 'cbcl-auth-shell-router-keypair 'public-key))

(defun sign (message)
  (gen_server:call 'cbcl-auth-shell-router-keypair (tuple 'sign message)))

;;; -----------------------------------------------------------------------
;;; gen_server callbacks
;;; -----------------------------------------------------------------------

(defun init (_args)
  (let ((path (keypair-path)))
    (case (load-or-generate path)
      ((tuple 'ok seed)
       (let* (((tuple pub priv) (cbcl-crypto-ed25519:keygen seed))
              (state (map 'public_key pub 'private_key priv)))
         ;; seed is not stored in state — only the derived keypair remains
         (tuple 'ok state)))
      ((tuple 'error reason)
       (logger:error "router_keypair could not be loaded from ~s: ~p" (list path reason))
       (tuple 'stop (tuple 'router_keypair_load_error reason))))))

(defun handle_call (req _from state)
  (case req
    ('public-key
     (tuple 'reply (maps:get 'public_key state) state))
    ((tuple 'sign message)
     (let ((sig (cbcl-crypto-ed25519:sign (maps:get 'private_key state) message)))
       (tuple 'reply sig state)))))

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

(defun keypair-path ()
  (case (application:get_env 'cbcl_router 'router_keypair_path)
    ((tuple 'ok path) path)
    ('undefined
     (filename:join (code:priv_dir 'cbcl_router) "router-keypair.bin"))))

(defun load-or-generate (path)
  (case (file:read_file path)
    ((tuple 'ok seed)
     (if (=:= (byte_size seed) 32)
       (tuple 'ok seed)
       (tuple 'error 'invalid_size)))
    ((tuple 'error 'enoent)
     ;; First start: generate a fresh seed and persist it.
     (let ((seed (cbcl-auth-shell-entropy:generate 32)))
       (persist-seed path seed)))
    ((tuple 'error reason)
     (tuple 'error reason))))

(defun persist-seed (path seed)
  (case (filelib:ensure_dir path)
    ('ok
     (case (file:write_file path seed)
       ('ok
        (case (file:change_mode path 384)  ; 0600 octal: owner rw, no group/world
          ('ok (tuple 'ok seed))
          ((tuple 'error reason) (tuple 'error reason))))
       ((tuple 'error reason)
        (tuple 'error reason))))
    ((tuple 'error reason)
     (tuple 'error reason))))
