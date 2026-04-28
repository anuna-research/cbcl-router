;;;; Pure core: Ed25519 key generation, signing, and verification.
;;;; No I/O. Callers supply entropy for keygen (shell responsibility).
;;;;
;;;; keygen(Seed :: binary(32)) -> {PublicKey :: binary(32), PrivateKey :: binary(64)}
;;;; sign(PrivateKey :: binary(64), Message :: binary()) -> Signature :: binary(64)
;;;; verify(PublicKey :: binary(32), Message :: binary(), Signature :: binary(64)) -> boolean()

(defmodule cbcl-crypto-ed25519
  (export
    (keygen 1)
    (sign 2)
    (verify 3)))

(defun keygen (seed)
  (let ((kp (enacl:sign_seed_keypair seed)))
    (tuple (mref kp 'public) (mref kp 'secret))))

(defun sign (private-key message)
  (enacl:sign_detached message private-key))

(defun verify (public-key message signature)
  ;; Malformed inputs may cause enacl to throw badarg; catch all and return false.
  (try
    (case (enacl:sign_verify_detached signature message public-key)
      ('true 'true)
      (_ 'false))
    (catch
      (_ 'false))))
