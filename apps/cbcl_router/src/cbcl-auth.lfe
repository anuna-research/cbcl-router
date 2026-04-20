;;;; Authentication — shared-secret stub.
;;;;
;;;; Implements enough of SPEC-004 REQ-417 for the skeleton to
;;;; actually authenticate. The full implementation needs:
;;;;   - argon2id verification of stored hashes (currently plaintext compare)
;;;;   - loopback-only bind enforcement
;;;;   - startup refusal when non-loopback without opt-in
;;;;   - dummy-verify on unknown key_id (timing invariance)
;;;;   - constant-time comparison (currently =:= — not constant-time!)
;;;;
;;;; Wire format per SPEC-004 REQ-417:
;;;;   Authorization: Bearer shr_<key_id>.<secret>

(defmodule cbcl-auth
  (export
    (authenticate 1)))

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

;; Returns {ok, Principal} or {error, Reason}.
;; Principal is a map: #{id, iss, scope}
(defun authenticate (req)
  (case (cowboy_req:header #"authorization" req 'undefined)
    ('undefined
     (tuple 'error 'no-authorization))
    (auth-value
     (parse-authorization auth-value))))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun parse-authorization (value)
  (cond
    ((starts-with? value #"Bearer shr_")
     (parse-shared-secret (strip-prefix value #"Bearer shr_")))
    ((starts-with? value #"Bearer ")
     ;; Could be JWT or DID — deferred.
     (tuple 'error 'scheme-not-supported))
    ('true
     (tuple 'error 'invalid-authorization))))

(defun starts-with? (subject prefix)
  (case (binary:match subject prefix)
    ((tuple 0 _) 'true)
    (_           'false)))

(defun strip-prefix (subject prefix)
  (binary:part subject
               (byte_size prefix)
               (- (byte_size subject) (byte_size prefix))))

(defun parse-shared-secret (token)
  (case (binary:split token #"." (list))
    ((list key-id secret)
     (verify-shared-secret key-id secret))
    (_
     (tuple 'error 'malformed-shared-secret))))

(defun verify-shared-secret (key-id secret)
  (case (lookup-key key-id)
    ('undefined
     ;; TODO: dummy-verify to prevent timing enumeration.
     (tuple 'error 'unknown-key))
    ((tuple expected principal-id scopes)
     (if (=:= expected secret)
       (tuple 'ok (map 'id    principal-id
                       'iss   (iolist_to_binary
                                (list #"shared_secret:" key-id))
                       'scope scopes))
       (tuple 'error 'secret-mismatch)))))

(defun lookup-key (key-id)
  ;; Read from application env. Each entry is a tuple:
  ;;   {key_id, plaintext_secret, principal_id, scopes}
  ;; Plaintext used here for skeleton clarity; replace with argon2id
  ;; verify against a hash-at-rest field. TODO(argon2): {key_id, hash,
  ;; principal_id, scopes} + argon2id:verify/2.
  (let ((keys (application:get_env 'cbcl_router 'shared_secret_keys '())))
    (case (lists:keyfind key-id 1 keys)
      ('false 'undefined)
      ((tuple _ secret principal-id scopes)
       (tuple secret principal-id scopes)))))
