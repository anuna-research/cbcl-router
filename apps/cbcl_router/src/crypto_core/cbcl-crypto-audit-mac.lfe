;;;; Pure core: HMAC-SHA256(k_audit, prev_entry_mac || entry_bytes) for
;;;; the tamper-evident audit chain (REQ-012).
;;;;
;;;; compute(KAudit :: binary(32), PrevMac :: binary(32), EntryBytes :: binary())
;;;;   -> MAC :: binary(32)

(defmodule cbcl-crypto-audit-mac
  (export
    (compute 3)))

(defun compute (k-audit prev-mac entry-bytes)
  (crypto:mac 'hmac 'sha256 k-audit
    (erlang:iolist_to_binary (list prev-mac entry-bytes))))
