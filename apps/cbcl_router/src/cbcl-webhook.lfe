;;;; cbcl-webhook: external webhook source ingestion (SPEC-012 REQ-010, CON-007,
;;;; ADR-008). An external source (CI, alerts, VCS) is authenticated by its own
;;;; scheme (V1: HMAC-SHA-256, e.g. GitHub X-Hub-Signature-256 — NOT a CBCL
;;;; signature, since the source is not a CBCL identity), then the hub mints an
;;;; on-behalf `tell` to the configured channel carrying the untrusted-external
;;;; provenance class. The source->{handle,channel} mapping is server-side and
;;;; immutable per source-id (never derived from the payload/path/headers). The
;;;; channel fan itself is the chat app (cross-repo); this module is the
;;;; router-side auth + mint + bounds.

(defmodule cbcl-webhook
  (export
    (source 1)
    (verify-hmac 3)
    (within-bounds? 2)
    (mint 4)))

;; source(Id) -> {ok, #{handle, channel, secret, template?}} | {error, unknown-source}
;; Server-side config (application env), immutable per source-id.
(defun source (id)
  (case (maps:find id (application:get_env 'cbcl_router 'webhook_sources (map)))
    ((tuple 'ok spec) (tuple 'ok spec))
    ('error           (tuple 'error 'unknown-source))))

;; verify-hmac(Secret, Body, SigHeader) -> boolean
;; RFC 2104 HMAC-SHA-256 over the body; SigHeader is GitHub-style "sha256=<hex>"
;; (or a bare hex). Constant-time comparison (no crypto:hash_equals here).
(defun verify-hmac (secret body sig-header)
  (let ((expected (binary:encode_hex (crypto:mac 'hmac 'sha256 secret body) 'lowercase))
        (got      (strip-sha256-prefix sig-header)))
    (ct-equal? expected got)))

(defun strip-sha256-prefix (h)
  (case (binary:split h #"=")
    ((list #"sha256" hex) hex)
    (_                    h)))

;; constant-time byte-compare: equal length AND zero XOR-accumulation
(defun ct-equal? (a b)
  (andalso (=:= (byte_size a) (byte_size b))
           (=:= 0 (ct-acc (binary_to_list a) (binary_to_list b) 0))))

(defun ct-acc
  (('() '() acc) acc)
  (((cons x xs) (cons y ys) acc) (ct-acc xs ys (bor acc (bxor x y)))))

;; within-bounds?(Body, MaxBytes) -> boolean
(defun within-bounds? (body max-bytes)
  (=< (byte_size body) max-bytes))

;; mint(Handle, Channel, SourceRef, Text) -> canonical CBCL bytes
;; (tell @<channel> "<text>" :from @<handle> :on-behalf "<ref>"
;;       :provenance untrusted-external)
;; The hub signs this with its key when fanning to the channel (chat app); the
;; provenance marker is inside the signed payload so it cannot be stripped.
(defun mint (handle channel source-ref text)
  (iolist_to_binary
    (list #"(tell @" channel #" " (cbcl-sexpr-render:render (tuple 'string text))
          #" :from @" handle
          #" :on-behalf " (cbcl-sexpr-render:render (tuple 'string source-ref))
          #" :provenance untrusted-external)")))
