;;;; Bootstrap-admin initialisation (REQ-013, ADR-008).
;;;;
;;;; Reads CBCL_ADMIN_PUBKEY from the environment at router startup,
;;;; validates it as a hex-encoded Ed25519 public key (64 hex chars / 32 bytes),
;;;; and registers (or overwrites) the "bootstrap-admin" entry in the agent
;;;; registry with capabilities=[admin], enrolled_by="system".
;;;;
;;;; init/0 must be called after the supervisor tree — specifically after
;;;; cbcl-auth-shell-registry — has started.  Returns ok on success;
;;;; returns {error, Reason} on failure.  The router MUST refuse to start
;;;; when this function returns an error.
;;;;
;;;; Re-registering on every restart is intentional (idempotent via
;;;; rotation=true).  Runtime revocation of "bootstrap-admin" is blocked
;;;; in the registry (BOOTSTRAP_ADMIN_IRREVOCABLE); demotion requires
;;;; removing CBCL_ADMIN_PUBKEY and restarting.

(defmodule cbcl-auth-shell-bootstrap-admin
  (export
    (init 0)
    (decode-admin-pubkey 1)))

;;; -----------------------------------------------------------------------
;;; Public API
;;; -----------------------------------------------------------------------

(defun init ()
  (case (os:getenv "CBCL_ADMIN_PUBKEY")
    ('false
     (io:format "FATAL: CBCL_ADMIN_PUBKEY is not set; the router requires a hex-encoded Ed25519 public key to start~n" '())
     (tuple 'error 'cbcl_admin_pubkey_missing))
    (hex-str
     (case (decode-admin-pubkey hex-str)
       ((tuple 'ok public-key)
        (do-register public-key hex-str))
       ((tuple 'error reason)
        (io:format "FATAL: CBCL_ADMIN_PUBKEY is malformed (~p); expected 64 hex characters (32-byte Ed25519 public key)~n"
                   (list reason))
        (tuple 'error 'cbcl_admin_pubkey_malformed))))))

;;; Validates and decodes a hex-encoded Ed25519 public key.
;;; Accepts the Erlang string (list of chars) returned by os:getenv/1.
;;; Returns {ok, 32-byte-binary} | {error, wrong_length | invalid_hex}.
(defun decode-admin-pubkey (hex-str)
  (try
    (let* ((hex-bin (list_to_binary hex-str))
           (hex-len (byte_size hex-bin)))
      (if (/= hex-len 64)
        (tuple 'error 'wrong_length)
        (tuple 'ok (binary:decode_hex hex-bin))))
  (catch
    ((tuple _ _ _) (tuple 'error 'invalid_hex)))))

;;; -----------------------------------------------------------------------
;;; Internals
;;; -----------------------------------------------------------------------

(defun do-register (public-key hex-str)
  (let ((meta (map 'rotation     'true
                   'capabilities (list 'admin)
                   'enrolled_by  #"system")))
    (case (cbcl-auth-shell-registry:register #"bootstrap-admin" public-key meta)
      ((tuple 'ok 'enrolled)
       (io:format "cbcl-lfe-router: bootstrap-admin registered (pubkey ~s...)~n"
                  (list (lists:sublist hex-str 8)))
       'ok)
      ((tuple 'error reason)
       (io:format "FATAL: bootstrap-admin registration failed: ~p~n" (list reason))
       (tuple 'error reason)))))
