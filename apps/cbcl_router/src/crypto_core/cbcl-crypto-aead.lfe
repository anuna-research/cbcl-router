;;;; Pure core: ChaCha20-Poly1305 AEAD encrypt/decrypt for enrollment payload.
;;;; No I/O. Deterministic given inputs.
;;;;
;;;; encrypt(Key :: binary(32), Nonce :: binary(12), Plaintext :: binary())
;;;;   -> Ciphertext :: binary()
;;;; decrypt(Key :: binary(32), Nonce :: binary(12), Ciphertext :: binary())
;;;;   -> {ok, Plaintext :: binary()} | {error, authentication_failed}

(defmodule cbcl-crypto-aead
  (export
    (encrypt 3)
    (decrypt 3)))

(defun encrypt (_key _nonce _plaintext)
  ;; TODO: implement via enacl:aead_chacha20poly1305_ietf_encrypt/3
  (error 'not_implemented))

(defun decrypt (_key _nonce _ciphertext)
  ;; TODO: implement via enacl:aead_chacha20poly1305_ietf_decrypt/3
  (error 'not_implemented))
