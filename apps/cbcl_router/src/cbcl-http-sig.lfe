;;;; cbcl-http-sig: HTTP Message Signatures (RFC 9421) verification for the signed
;;;; HTTP producer ingress (SPEC-012 REQ-006, CON-005). Profiled to the mandated
;;;; case: alg ed25519; covered components @method, @target-uri, content-digest;
;;;; signature params created/expires/keyid/nonce. Body integrity via a RFC 9530
;;;; Content-Digest covered by the signature.
;;;;
;;;; This is profile-specific (not a general RFC 9421 library): it builds the
;;;; signature base for exactly these components and verifies an Ed25519
;;;; signature over it.

(defmodule cbcl-http-sig
  (export
    (content-digest 1)
    (digest-matches? 2)
    (signature-base 4)
    (verify 8)
    (authenticate-request 8)
    (idempotency-token 3)))

;; CON-005: bind a producer's Idempotency-Key to its keyid + the body's content
;; digest, so the same client key cannot be replayed across a different body or
;; principal. The bound token is what the dedup layer (SPEC-011) keys on.
(defun idempotency-token (client-key keyid content-digest)
  (base64:encode
    (crypto:hash 'sha256
      (iolist_to_binary (list client-key #":" keyid #":" content-digest)))))

;; RFC 9530 Content-Digest for a body: sha-256=:<base64(sha256(body))>:
(defun content-digest (body)
  (iolist_to_binary
    (list #"sha-256=:" (base64:encode (crypto:hash 'sha256 body)) #":")))

;; True iff the given Content-Digest header value matches the body.
(defun digest-matches? (header body)
  (=:= header (content-digest body)))

;; RFC 9421 §2.5 signature base for our fixed component set (@method,
;; @target-uri, content-digest). `sig-params` is the Signature-Input value
;; (the `(...)` component list plus `;created=...;keyid=...` etc.) — reused
;; verbatim as the @signature-params line and as the bytes the client signed.
;; No trailing newline after @signature-params.
(defun signature-base (method target-uri content-digest sig-params)
  (iolist_to_binary
    (list #"\"@method\": "            method        #"\n"
          #"\"@target-uri\": "        target-uri    #"\n"
          #"\"content-digest\": "     content-digest #"\n"
          #"\"@signature-params\": "  sig-params)))

;; verify(Method, TargetURI, DigestHeader, Body, SigInput, SigB64, PubkeyFn, Now)
;;   -> 'ok | {error, Reason}
;; PubkeyFn :: (KeyId) -> {ok, Ed25519Pub} | error. Now :: unix seconds.
;; Checks (in order): body digest matches the covered Content-Digest; the covered
;; component set includes @method/@target-uri/content-digest; created/expires
;; freshness; keyid resolves; and the Ed25519 signature over the RFC 9421 base.
;; Replay (nonce) defence is layered on by the caller (http-replay-defense).
(defun verify (method target digest-hdr body sig-input sig-b64 pubkey-fn now)
  (let ((created (int-param sig-input #"created"))
        (expires (int-param sig-input #"expires"))
        (keyid   (str-param sig-input #"keyid")))
    (cond
      ((not (digest-matches? digest-hdr body))     (tuple 'error 'digest-mismatch))
      ((not (covers-required? sig-input))          (tuple 'error 'missing-component))
      ;; created, expires, and keyid are all REQUIRED — without expires the
      ;; signature would have an unbounded validity window once its nonce is
      ;; swept from the replay store (CON-005).
      ((orelse (orelse (=:= created 'undefined) (=:= expires 'undefined))
               (=:= keyid 'undefined))
       (tuple 'error 'malformed-sig-input))
      ((> created now)  (tuple 'error 'not-yet-valid))
      ((< expires now)  (tuple 'error 'expired))
      ('true
       (case (funcall pubkey-fn keyid)
         ((tuple 'ok pk)
          (case (catch (cbcl-crypto-ed25519:verify
                         pk (signature-base method target digest-hdr sig-input)
                         (base64:decode sig-b64)))
            ('true 'ok)
            (_     (tuple 'error 'bad-signature))))
         (_ (tuple 'error 'unknown-key)))))))

;; authenticate-request: parse the Signature-Input / Signature / Content-Digest
;; header VALUES (single labelled signature, e.g. `sig1=...`), verify, and on
;; success return the producer principal (the keyid).
;;   -> {ok, KeyId} | {error, Reason}
(defun authenticate-request (method target sig-input-hdr signature-hdr digest-hdr
                             body pubkey-fn now)
  (case (tuple (split-label sig-input-hdr) (split-label signature-hdr))
    ((tuple (tuple 'ok _l1 si-value) (tuple 'ok _l2 sig-raw))
     (case (verify method target digest-hdr body si-value
                   (strip-colons sig-raw) pubkey-fn now)
       ('ok  (tuple 'ok (str-param si-value #"keyid") (str-param si-value #"nonce")))
       (err  err)))
    (_ (tuple 'error 'malformed-signature-headers))))

;; "label=value" -> {ok, Label, Value} splitting on the FIRST '='
(defun split-label (hdr)
  (case (binary:split hdr #"=")
    ((list label value) (tuple 'ok label value))
    (_                   (tuple 'error 'no-label))))

;; the Signature value is :base64: — strip the wrapping colons
(defun strip-colons (raw)
  (let ((n (byte_size raw)))
    (if (>= n 2)
      (binary:part raw 1 (- n 2))
      raw)))

(defun covers-required? (s)
  (andalso (=/= 'nomatch (binary:match s #"\"@method\""))
           (=/= 'nomatch (binary:match s #"\"@target-uri\""))
           (=/= 'nomatch (binary:match s #"\"content-digest\""))))

(defun str-param (s name)
  (case (re:run s (iolist_to_binary (list name #"=\"([^\"]*)\""))
                (list (tuple 'capture 'all_but_first 'binary)))
    ((tuple 'match (list v)) v)
    (_                       'undefined)))

(defun int-param (s name)
  (case (re:run s (iolist_to_binary (list name #"=([0-9]+)"))
                (list (tuple 'capture 'all_but_first 'binary)))
    ((tuple 'match (list v)) (binary_to_integer v))
    (_                       'undefined)))
