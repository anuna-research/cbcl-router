;;;; Pure core: ChaCha20-Poly1305 AEAD encrypt/decrypt for enrollment payload.
;;;; No I/O. Deterministic given inputs. AAD is mandatory.
;;;;
;;;; encrypt(Key :: binary(32), Nonce :: binary(12), AAD :: binary(), Plaintext :: binary())
;;;;   -> Ciphertext :: binary()
;;;; decrypt(Key :: binary(32), Nonce :: binary(12), AAD :: binary(), Ciphertext :: binary())
;;;;   -> {ok, Plaintext :: binary()} | {error, payload_tampered}

(defmodule cbcl-crypto-aead
  (export
    (encrypt 4)
    (decrypt 4)))

(defun encrypt (key nonce aad plaintext)
  (enacl:aead_chacha20poly1305_ietf_encrypt plaintext aad nonce key))

(defun decrypt (key nonce aad ciphertext)
  ;; enacl returns Plaintext :: binary() on success, {error, failed_verification} on failure
  (case (enacl:aead_chacha20poly1305_ietf_decrypt ciphertext aad nonce key)
    (`#(error ,_) #(error payload_tampered))
    (plaintext    `#(ok ,plaintext))))
