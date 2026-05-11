;;;; cbcl-parser: thin facade over the cbcl-erl NIF (cbcl-rs/SPEC-009).
;;;;
;;;; Exposes the two public functions the router's call sites use
;;;; (parse-message/1 and parse-message-lax/1). Internals translate the
;;;; NIF's BEAM-idiomatic shape into the LFE-tagged-AST shape the
;;;; dispatcher and ingress handlers consume:
;;;;
;;;;   - performative atom -> binary
;;;;   - recipient <<"@bob">> -> <<"bob">>          (sigil stripped)
;;;;   - content bare term -> tagged AST tuple     ({string,_}|{integer,_}|...)
;;;;   - params keyword values: same tagging applied
;;;;   - top-level :thread folded back into params for caller compatibility
;;;;   - wrapper atom with_limits -> binary <<"with-limits">>
;;;;   - meta dialect_def list -> operation/query_type/dialect_name
;;;;
;;;; The strict-mode post-validation rejects inputs the NIF accepts
;;;; loosely but the router's contract considers errors: unknown
;;;; performatives, and tell/ask/reply without a recipient.

(defmodule cbcl-parser
  (export
    (parse-message 1)        ; Binary -> {ok, Message} | {error, Reason}
    (parse-message-lax 1)))  ; as parse-message, custom performatives allowed

;; --------------------------------------------------------------------
;; public entry points
;; --------------------------------------------------------------------

(defun parse-message (bytes)
  (let ((start (erlang:monotonic_time 'microsecond)))
    (let ((result (parse-message-impl bytes)))
      (emit-parse-metrics start result)
      result)))

(defun parse-message-lax (bytes)
  (let ((start (erlang:monotonic_time 'microsecond)))
    (let ((result (parse-message-lax-impl bytes)))
      (emit-parse-metrics start result)
      result)))

(defun parse-message-impl (bytes)
  (case (catch (cbcl_erl:parse_message bytes))
    ((tuple 'ok nif-msg)
     (let ((msg (nif->lfe nif-msg)))
       (case (lfe-strict-validate msg)
         ('ok                   (tuple 'ok msg))
         ((tuple 'error reason) (tuple 'error reason)))))
    ((tuple 'error reason)  (tuple 'error reason))
    (other                  (tuple 'error (tuple 'nif-crash other)))))

(defun parse-message-lax-impl (bytes)
  (case (catch (cbcl_erl:parse_message_lax bytes))
    ((tuple 'ok nif-msg)    (tuple 'ok (nif->lfe-simple nif-msg)))
    ((tuple 'error reason)  (tuple 'error reason))
    (other                  (tuple 'error (tuple 'nif-crash other)))))

;; --------------------------------------------------------------------
;; metrics — SPEC-008 OBS-001 + OBS-002. Failures are caught and dropped
;; so observability cannot crash the parse hot path.
;; --------------------------------------------------------------------

(defun emit-parse-metrics (start-us result)
  (let* ((outcome   (case result
                      ((tuple 'ok _) #"ok")
                      (_             #"error")))
         (elapsed-s (/ (- (erlang:monotonic_time 'microsecond) start-us)
                       1000000.0)))
    (catch (prometheus_counter:inc #"cbcl_router_parse_total"
                                   (list outcome)))
    (catch (prometheus_histogram:observe #"cbcl_router_parse_duration_seconds"
                                         '() elapsed-s))))

;; --------------------------------------------------------------------
;; strict-mode post-validation
;; --------------------------------------------------------------------

(defun CORE-PERFORMATIVES ()
  (list #"tell" #"ask" #"reply" #"error" #"ok" #"cancel" #"hello" #"bye"))

(defun REQUIRES-RECIPIENT ()
  ;; tell and ask must have a recipient. reply / ok / error / cancel /
  ;; hello / bye are valid without one (e.g. broadcast cancel).
  (list #"tell" #"ask"))

(defun lfe-strict-validate (msg)
  ;; Top-level simple messages are strict; (lang …) and meta variants
  ;; pass through unchanged. Wrapped messages recurse into their inner.
  (case (maps:get 'kind msg 'unknown)
    ('simple-message  (validate-simple-strict msg))
    ('wrapped-message (lfe-strict-validate (maps:get 'inner msg #m())))
    (_                'ok)))

(defun validate-simple-strict (msg)
  (let ((perf      (maps:get 'performative msg))
        (recipient (maps:get 'recipient msg 'undefined)))
    (cond
      ((not (lists:member perf (CORE-PERFORMATIVES)))
       (tuple 'error 'unknown-performative))
      ((and (lists:member perf (REQUIRES-RECIPIENT))
            (=:= recipient 'undefined))
       (tuple 'error 'missing-recipient))
      ('true 'ok))))

;; --------------------------------------------------------------------
;; NIF -> LFE translation
;; --------------------------------------------------------------------

(defun nif->lfe (nif-msg)
  (case (maps:get 'type nif-msg 'unknown)
    ('simple   (nif->lfe-simple nif-msg))
    ('dialect  (nif->lfe-dialect nif-msg))
    ('wrapped  (nif->lfe-wrapped nif-msg))
    ('meta     (nif->lfe-meta nif-msg))
    (_         nif-msg)))

(defun nif->lfe-simple (nif-msg)
  ;; The NIF stores `:thread` as a top-level structural field. Fold it
  ;; back into the params keyword map so callers see the same flat
  ;; view the LFE parser used to produce. `sender` and `caused_by` are
  ;; SPEC-002 NIF additions never produced by the LFE parser — drop.
  (let* ((nif-params (maps:get 'params nif-msg #m()))
         (kwmap0     (nif-params->kwmap nif-params))
         (kwmap      (case (maps:get 'thread nif-msg 'undefined)
                       ('undefined kwmap0)
                       (t (when (is_binary t))
                          (maps:put #"thread" (tuple 'string t) kwmap0))
                       (_ kwmap0))))
    (map 'kind         'simple-message
         'performative (nif-perf->binary (maps:get 'performative nif-msg))
         'recipient    (strip-recipient (maps:get 'recipient nif-msg 'undefined))
         'content      (nif-content->ast (maps:get 'content nif-msg 'undefined))
         'params       kwmap)))

(defun nif->lfe-dialect (nif-msg)
  (map 'kind    'dialect-message
       'dialect (maps:get 'dialect nif-msg)
       'message (nif->lfe-simple (maps:get 'inner nif-msg))))

(defun nif->lfe-wrapped (nif-msg)
  (let* ((wrapper (maps:get 'wrapper nif-msg))
         (inner   (nif->lfe (maps:get 'inner nif-msg)))
         (params  (nif-params->kwmap (maps:get 'params nif-msg #m()))))
    (case wrapper
      ('signed
       (let ((positional (maps:get 'positional
                                   (maps:get 'params nif-msg #m()) '())))
         (map 'kind      'wrapped-message
              'wrapper   #"signed"
              'signature (case positional
                           ((cons s _) s)
                           (_ #""))
              'inner     inner)))
      ('envelope
       (map 'kind    'wrapped-message
            'wrapper #"envelope"
            'inner   inner
            'params  params))
      ;; cbcl-erl emits the wrapper atom as `with_limits` — rustler
      ;; atoms can't contain hyphens — so the LFE-side rendering
      ;; converts back to the canonical hyphenated binary.
      ('with_limits
       (map 'kind    'wrapped-message
            'wrapper #"with-limits"
            'inner   inner
            'limits  params))
      (_
       (map 'kind 'wrapped-message
            'wrapper (atom_to_binary wrapper 'utf8)
            'inner inner)))))

(defun nif->lfe-meta (nif-msg)
  ;; cbcl-erl encodes meta as `#{type => meta, dialect_def => [SExpr...]}`.
  ;; The first element of dialect_def is the operation symbol; the rest
  ;; is the payload. The facade normalises the three meta operations
  ;; defined by cbcl-rs (define, teach, query) into structured maps so
  ;; downstream consumers don't need to walk the SExpr.
  (case (maps:get 'dialect_def nif-msg '())
    ((cons (tuple 'symbol #"query")
           (cons (cons (tuple 'symbol qtype)
                       (cons (tuple 'symbol dname) '()))
                 '()))
     (map 'kind         'meta-message
          'operation    #"query"
          'query_type   qtype
          'dialect_name dname))
    ((cons (tuple 'symbol #"define")
           (cons (tuple 'symbol dname) _rest))
     (map 'kind         'meta-message
          'operation    #"define"
          'dialect_name dname))
    ;; (meta (teach <@recipient> (define <name> ...))) — REQ-210 gossip.
    ;; The inner define is preserved verbatim so consumers (e.g. the
    ;; SPEC-009 dispatcher) can canonicalise + hash it for content
    ;; addressing.
    ((cons (tuple 'symbol #"teach")
           (cons (tuple 'symbol recipient-sym)
                 (cons inner-define _rest)))
     (map 'kind         'meta-message
          'operation    #"teach"
          'recipient    (strip-recipient-sym recipient-sym)
          'inner        inner-define
          'dialect_name (extract-define-name inner-define)))
    ;; (meta (subscribe (speak? <pattern>))) — SPEC-009 slice 2.
    ;; Agent declares forward-looking interest: "push me any future
    ;; dialect whose name matches <pattern>". The pattern is the
    ;; second element of the inner (speak? ...) form. cbcl-rs has no
    ;; subscribe primitive yet; this rides the open meta-operation
    ;; slot and may move upstream later.
    ((cons (tuple 'symbol #"subscribe")
           (cons (cons (tuple 'symbol #"speak?")
                       (cons (tuple 'symbol pattern) '()))
                 '()))
     (map 'kind      'meta-message
          'operation #"subscribe"
          'pattern   pattern))
    ;; (meta (unsubscribe)) — SPEC-009 slice 3. Drop the agent's
    ;; subscription explicitly without disconnecting. Pattern is
    ;; implicit (the agent's single registered subscription).
    ((cons (tuple 'symbol #"unsubscribe") '())
     (map 'kind      'meta-message
          'operation #"unsubscribe"))
    ;; (meta (query (list))) — SPEC-009 slice 3. Enumerate known
    ;; dialects. No name parameter; the router returns every dialect
    ;; in its store.
    ((cons (tuple 'symbol #"query")
           (cons (cons (tuple 'symbol #"list") '()) '()))
     (map 'kind         'meta-message
          'operation    #"query"
          'query_type   #"list"))
    ((cons (tuple 'symbol #"query") (cons inner '()))
     (map 'kind      'meta-message
          'operation #"query"
          'expr      inner))
    (other
     (map 'kind      'meta-message
          'operation #"other"
          'expr      other))))

(defun strip-recipient-sym (sym)
  ;; `@router` arrives as <<"@router">>; strip the sigil for parity
  ;; with strip-recipient on simple messages.
  (case sym
    (#"" #"")
    (b (when (is_binary b))
     (case (binary:first b)
       (64 (binary:part b 1 (- (byte_size b) 1)))
       (_  b)))))

(defun extract-define-name (sexpr)
  ;; The NIF represents nested lists as bare cons cells of tagged
  ;; tuples. A `(define <name> ...)` form's name is the second element.
  (case sexpr
    ((cons (tuple 'symbol #"define")
           (cons (tuple 'symbol name) _))
     name)
    (_ 'undefined)))

;; --------------------------------------------------------------------
;; small translation helpers
;; --------------------------------------------------------------------

(defun nif-perf->binary
  (((tuple 'custom bin)) bin)
  ((a) (when (is_atom a)) (atom_to_binary a 'utf8))
  ((b) (when (is_binary b)) b))

(defun strip-recipient
  (('undefined) 'undefined)
  ((b) (when (is_binary b))
   ;; cbcl-erl returns `<<"@bob">>` (the @ sigil is preserved); the
   ;; LFE-shape contract historically peels it.
   (case b
     (#"" #"")
     (_ (case (binary:first b)
          (64 (binary:part b 1 (- (byte_size b) 1)))   ; 64 = `@`
          (_ b))))))

(defun nif-content->ast (content)
  ;; LFE-shape AST tags: `string`, `integer`, `float`, `boolean`, `list`.
  ;; Lossy on ambiguous edge cases (e.g. a string that lexes as a number),
  ;; but matches what callers expect.
  (cond
    ((=:= content 'undefined) 'undefined)
    ((is_binary content)      (tuple 'string content))
    ((is_integer content)     (tuple 'integer content))
    ((is_float content)       (tuple 'float content))
    ((=:= content 'true)      (tuple 'boolean 'true))
    ((=:= content 'false)     (tuple 'boolean 'false))
    ((is_list content)
     (cons 'list (lists:map #'nif-content->ast/1 content)))
    ('true content)))

(defun nif-params->kwmap (nif-params)
  ;; LFE-shape params is a flat keyword map whose values are tagged
  ;; AST tuples. cbcl-erl gives bare values under `keyword`, plus a
  ;; separate `positional` slot the wrapped-message handlers consume.
  (case nif-params
    (m (when (is_map m))
     (maps:from_list
       (lists:map
         (lambda (kv)
           (tuple (element 1 kv) (nif-content->ast (element 2 kv))))
         (maps:to_list (maps:get 'keyword m #m())))))
    (_ #m())))
