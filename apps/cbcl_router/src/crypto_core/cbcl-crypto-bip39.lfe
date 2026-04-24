;;;; Pure core: BIP39 wordlist encoding/decoding for 3-word enrollment phrases.
;;;; No I/O. No shared state. Deterministic.
;;;;
;;;; encode(Indices) -> Phrase :: [string()]
;;;;   Encodes 3 word indices (11-bit each) to a 3-word BIP39 phrase.
;;;; decode(Phrase) -> {ok, Indices} | {error, Reason}
;;;;   Decodes a 3-word phrase to word indices; validates all words in wordlist.

(defmodule cbcl-crypto-bip39
  (export
    (encode 1)
    (decode 1)
    (valid-word? 1)))

(defun encode (_indices)
  ;; TODO: implement
  (error 'not_implemented))

(defun decode (_phrase)
  ;; TODO: implement
  (error 'not_implemented))

(defun valid-word? (_word)
  ;; TODO: implement
  (error 'not_implemented))
