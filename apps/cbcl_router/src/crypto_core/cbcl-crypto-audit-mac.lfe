;;;; Pure core: HMAC-SHA256(k_audit, prev_entry_mac || entry_bytes) for
;;;; the tamper-evident audit chain (REQ-012).
;;;;
;;;; compute(KAudit :: binary(32), PrevMac :: binary(32), EntryBytes :: binary())
;;;;   -> MAC :: binary(32)

(defmodule cbcl-crypto-audit-mac
  (export
    (compute 3)))

(defun compute (_k-audit _prev-mac _entry-bytes)
  ;; TODO: implement via crypto:mac/4
  (error 'not_implemented))
