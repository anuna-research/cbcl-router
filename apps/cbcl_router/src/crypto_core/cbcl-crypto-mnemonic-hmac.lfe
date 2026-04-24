;;;; Pure core: HMAC-SHA256(k_mnemonic, entropy) for mnemonic identity in store.
;;;; Used to store a non-reversible token identifying a consumed enrollment phrase.
;;;;
;;;; compute(KMnemonic :: binary(32), Entropy :: binary()) -> HMAC :: binary(32)

(defmodule cbcl-crypto-mnemonic-hmac
  (export
    (compute 2)))

(defun compute (_k-mnemonic _entropy)
  ;; TODO: implement via crypto:mac/4
  (error 'not_implemented))
