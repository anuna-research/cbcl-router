;;;; cbcl-hello: extract the signed-member hello's identity fields (SPEC-012
;;;; CON-001 / hello-key-binding). `(hello @router :from @agent :key "<b64>"
;;;; :dialects (...))` -> {ok, #{pubkey, agent-id, dialects}} | {error, Reason}.
;;;;
;;;; The pubkey is the b64-decoded Ed25519 public key (must be 32 bytes); the
;;;; agent-id is the sigil-stripped :from handle. Used by cbcl-agent-ws to bind
;;;; the verifying key at connect before per-frame verification (REQ-001).

(defmodule cbcl-hello
  (export
    (fields 1)))

(defun fields (payload)
  (case (cbcl-parser:parse-message payload)
    ((tuple 'ok msg)
     (case (maps:get 'performative msg 'undefined)
       (#"hello" (from-hello msg))
       (_        (tuple 'error 'not-hello))))
    (_ (tuple 'error 'unparseable))))

(defun from-hello (msg)
  (let ((params (maps:get 'params msg (map))))
    (case (maps:get #"key" params 'undefined)
      ('undefined (tuple 'error 'no-key))
      (key-tagged
       (case (decode-key (unwrap key-tagged))
         ((tuple 'ok pk)
          (tuple 'ok (map 'pubkey   pk
                          'agent-id (strip-sigil (unwrap (maps:get #"from" params #"")))
                          'dialects (unwrap-list (maps:get #"dialects" params (list 'list))))))
         (err err))))))

(defun decode-key (b64)
  ;; strict mode: reject non-canonical base64 (canonical-only hygiene). A wrong
  ;; or malformed key would fail the PoP signature anyway, but we reject early.
  (case (catch (base64:decode b64 (map 'mode 'strict)))
    (k (when (andalso (is_binary k) (=:= (byte_size k) 32)))
     (tuple 'ok k))
    (_ (tuple 'error 'bad-key))))

;; Unwrap an AST-tagged string/symbol back to its raw binary.
(defun unwrap
  (((tuple 'string b)) b)
  (((tuple 'symbol b)) b)
  ((other) other))

(defun unwrap-list
  (((cons 'list items)) (lists:map #'unwrap/1 items))
  ((other) other))

;; Strip a leading `@` sigil (byte 64) from a handle.
(defun strip-sigil
  ((#"") #"")
  ((b) (when (is_binary b))
   (case (binary:first b)
     (64 (binary:part b 1 (- (byte_size b) 1)))
     (_  b))))
