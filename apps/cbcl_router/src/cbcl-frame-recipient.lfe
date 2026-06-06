;;;; cbcl-frame-recipient: the recipient-fn for cbcl-frame-verify.
;;;;
;;;; Resolves a parsed CBCL payload to its single canonical recipient handle
;;;; (CON-002 v0.5.2), which the signed-member envelope binds as `audience` and
;;;; which the hub routes on. Sigil-stripped, matching cbcl-parser. Returns
;;;; 'undefined for an unparseable or recipient-less frame so the caller can
;;;; fail closed.
;;;;
;;;; Not in crypto_core: it depends on the CBCL parser NIF, not crypto.

(defmodule cbcl-frame-recipient
  (export
    (extract 1)))

;; The substrate handle — meta operations (other than teach) address the hub.
(defun substrate-handle () #"router")

(defun extract (payload)
  (case (cbcl-parser:parse-message payload)
    ((tuple 'ok msg) (recipient-of msg))
    (_               'undefined)))

(defun recipient-of (msg)
  (case (maps:get 'kind msg 'unknown)
    ('simple-message  (simple-recipient msg))
    ('dialect-message (recipient-of (maps:get 'message msg (map))))
    ('wrapped-message (recipient-of (maps:get 'inner msg (map))))
    ('meta-message    (meta-recipient msg))
    (_                'undefined)))

;; tell/ask carry an explicit recipient (parser-enforced). A recipient-less
;; terminal (reply/error/ok/cancel/bye) is hub-correlated by thread/receipt, so
;; its canonical audience is the substrate (CON-002 v0.5.2).
(defun simple-recipient (msg)
  (case (maps:get 'recipient msg 'undefined)
    ('undefined (substrate-handle))
    (r          r)))

;; teach is addressed to a named recipient; every other meta op addresses the
;; substrate (the hub itself).
(defun meta-recipient (msg)
  (case (maps:get 'operation msg 'undefined)
    (#"teach" (maps:get 'recipient msg (substrate-handle)))
    (_        (substrate-handle))))
