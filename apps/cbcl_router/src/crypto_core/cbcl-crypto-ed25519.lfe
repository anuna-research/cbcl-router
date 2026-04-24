;;;; Pure core: Ed25519 key generation, signing, and verification.
;;;; No I/O. Callers supply entropy for keygen (shell responsibility).
;;;;
;;;; keygen(Seed :: binary(32)) -> {PublicKey :: binary(32), PrivateKey :: binary(32)}
;;;; sign(PrivateKey :: binary(32), Message :: binary()) -> Signature :: binary(64)
;;;; verify(PublicKey :: binary(32), Message :: binary(), Signature :: binary(64)) -> boolean()

(defmodule cbcl-crypto-ed25519
  (export
    (keygen 1)
    (sign 2)
    (verify 3)))

(defun keygen (_seed)
  ;; TODO: implement via enacl:sign_keypair_from_seed/1
  (error 'not_implemented))

(defun sign (_private-key _message)
  ;; TODO: implement via enacl:sign_detached/2
  (error 'not_implemented))

(defun verify (_public-key _message _signature)
  ;; TODO: implement via enacl:sign_verify_detached/3
  (error 'not_implemented))
