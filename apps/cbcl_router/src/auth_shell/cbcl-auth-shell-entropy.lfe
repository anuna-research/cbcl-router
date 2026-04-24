;;;; Effectful shell: reads cryptographically secure random bytes from the OS.
;;;; Wraps /dev/urandom / getrandom(2) via crypto:strong_rand_bytes/1.
;;;;
;;;; generate(N :: pos_integer()) -> binary(N)

(defmodule cbcl-auth-shell-entropy
  (export
    (generate 1)))

(defun generate (_n)
  ;; TODO: implement via crypto:strong_rand_bytes/1
  (error 'not_implemented))
