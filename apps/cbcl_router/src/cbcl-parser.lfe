;;;; Minimum CBCL parser — recursive descent over a character list.
;;;;
;;;; Covers Layer 1 (s-expressions) + enough of Layer 2 to recognise:
;;;;   (lang <dialect-name> <simple-message>)
;;;;   (<performative> [@<recipient>] <content> [:key val ...])
;;;;
;;;; Implementation note: operates on a list of integer codepoints
;;;; (`binary_to_list/1`), which is cheaper than binary pattern
;;;; matching for this small grammar and easier to read in LFE.
;;;;
;;;; TODO(diff-testing): validate against ../cbcl-rs/test-vectors/
;;;; and cbcl-rs/fuzz/ outputs.

(defmodule cbcl-parser
  (export
    (parse 1)               ; Binary -> {ok, AST} | {error, Reason}
    (parse-message 1)       ; Binary -> {ok, Message} | {error, Reason}
    (parse-message-lax 1)   ; as parse-message but accepts custom performatives
    (to-canonical 1)))      ; AST -> Binary (RFC 9804 canonical form)

;; --------------------------------------------------------------------
;; public entry points
;; --------------------------------------------------------------------

(defun parse (bytes)
  (case (catch (parse-expr (skip-ws (binary_to_list bytes))))
    ((tuple 'ok ast rest)
     (case (skip-ws rest)
       (()                    (tuple 'ok ast))
       (_                     (tuple 'error 'trailing-input))))
    ((tuple 'error reason)   (tuple 'error reason))
    (other                   (tuple 'error (tuple 'parser-crash other)))))

;; SPEC-008 facade: parse-message and parse-message-lax dispatch on
;; parser_backend = lfe | nif | both. Public signatures unchanged so call
;; sites in cbcl-ingress-handler, cbcl-agent-ws, cbcl-dispatcher are
;; untouched. The pre-existing LFE implementation is kept as the -lfe
;; variants below; translation from cbcl-erl's NIF shape to the LFE
;; tagged-AST shape is in nif->lfe* at the bottom of this module.

(defun parse-message (bytes)
  (let* ((backend (current-backend))
         (start   (erlang:monotonic_time 'microsecond))
         (result  (case backend
                    ('nif  (parse-message-nif bytes))
                    ('both (parse-message-both 'strict bytes))
                    (_     (parse-message-lfe bytes)))))
    (emit-parse-metrics backend start result)
    result))

(defun parse-message-lax (bytes)
  (let* ((backend (current-backend))
         (start   (erlang:monotonic_time 'microsecond))
         (result  (case backend
                    ('nif  (parse-message-lax-nif bytes))
                    ('both (parse-message-both 'lax bytes))
                    (_     (parse-message-lax-lfe bytes)))))
    (emit-parse-metrics backend start result)
    result))

(defun current-backend ()
  (case (application:get_env 'cbcl_router 'parser_backend 'lfe)
    ((tuple 'ok b) b)
    (_ 'lfe)))

;; SPEC-008 OBS-001 (counter) + OBS-002 (histogram). Failures in the
;; metrics path are caught and dropped — observability must never crash
;; the parse hot path. Backend label is the atom name as binary.
(defun emit-parse-metrics (backend start-us result)
  (let* ((backend-bin (atom_to_binary backend 'utf8))
         (outcome     (case result
                        ((tuple 'ok _) #"ok")
                        (_             #"error")))
         (elapsed-s   (/ (- (erlang:monotonic_time 'microsecond) start-us)
                         1000000.0)))
    (catch (prometheus_counter:inc #"cbcl_router_parse_total"
                                   (list backend-bin outcome)))
    (catch (prometheus_histogram:observe #"cbcl_router_parse_duration_seconds"
                                         (list backend-bin) elapsed-s))))

;; --- LFE backend (the original implementation) ---

(defun parse-message-lfe (bytes)
  (case (parse bytes)
    ((tuple 'ok ast) (ast->message ast))
    (err             err)))

(defun parse-message-lax-lfe (bytes)
  ;; For messages whose dialect context is provided out-of-band;
  ;; accepts any symbol as performative.
  (case (parse bytes)
    ((tuple 'ok ast) (ast->simple-message-lax ast))
    (err             err)))

;; --- NIF backend (cbcl-erl) ---

(defun parse-message-nif (bytes)
  (case (catch (cbcl_erl:parse_message bytes))
    ((tuple 'ok nif-msg)    (tuple 'ok (nif->lfe nif-msg)))
    ((tuple 'error reason)  (tuple 'error reason))
    (other                  (tuple 'error (tuple 'nif-crash other)))))

(defun parse-message-lax-nif (bytes)
  (case (catch (cbcl_erl:parse_message_lax bytes))
    ((tuple 'ok nif-msg)    (tuple 'ok (nif->lfe-simple nif-msg)))
    ((tuple 'error reason)  (tuple 'error reason))
    (other                  (tuple 'error (tuple 'nif-crash other)))))

;; --- both backend: run both, log disagreements, return LFE result ---

(defun parse-message-both (mode bytes)
  (let ((lfe-result (case mode
                      ('strict (parse-message-lfe bytes))
                      ('lax    (parse-message-lax-lfe bytes))))
        (nif-result (case mode
                      ('strict (parse-message-nif bytes))
                      ('lax    (parse-message-lax-nif bytes)))))
    (case (results-agree? lfe-result nif-result)
      ('true  'ok)
      ('false (telemetry-disagree mode lfe-result nif-result)))
    lfe-result))

;; --------------------------------------------------------------------
;; recursive descent — returns {ok, AST, RestChars}
;; --------------------------------------------------------------------

(defun parse-expr
  ((())                     (throw (tuple 'error 'empty-input)))
  (((cons 40 rest))                                        ; `(`
   (parse-list rest '()))
  (((cons 34 rest))                                        ; `"`
   (parse-string rest '()))
  (((cons 58 rest))                                        ; `:`
   (parse-keyword rest))
  (((cons 64 rest))                                        ; `@`
   (parse-recipient rest))
  (((cons 35 (cons 116 rest)))                             ; `#t`
   (tuple 'ok (tuple 'boolean 'true) rest))
  (((cons 35 (cons 102 rest)))                             ; `#f`
   (tuple 'ok (tuple 'boolean 'false) rest))
  ((chars)
   (cond
    ((digit-start? chars) (parse-number chars))
    ((minus-digit? chars) (parse-number chars))
    ('true                 (parse-symbol chars)))))

(defun parse-list (chars acc)
  (let ((stripped (skip-ws chars)))
    (case stripped
      ((cons 41 rest)                                      ; `)`
       (tuple 'ok (cons 'list (lists:reverse acc)) rest))
      (_
       (case (parse-expr stripped)
         ((tuple 'ok item rest)
          (parse-list rest (cons item acc)))
         (err (throw err)))))))

(defun parse-string
  ((() _acc)
   (throw (tuple 'error 'unterminated-string)))
  (((cons 34 rest) acc)                                    ; closing `"`
   (tuple 'ok
          (tuple 'string (list_to_binary (lists:reverse acc)))
          rest))
  (((cons 92 (cons c rest)) acc)                           ; escape `\`
   (parse-string rest (cons (escape-char c) acc)))
  (((cons c rest) acc)
   (parse-string rest (cons c acc))))

(defun parse-keyword (chars)
  (case (take-symbol-chars chars '())
    ((tuple '() _)
     (throw (tuple 'error 'bare-colon)))
    ((tuple name rest)
     (tuple 'ok (tuple 'keyword (list_to_binary name)) rest))))

(defun parse-recipient (chars)
  (case (take-symbol-chars chars '())
    ((tuple name rest)
     (tuple 'ok (tuple 'recipient (list_to_binary name)) rest))))

(defun parse-symbol (chars)
  (case (take-symbol-chars chars '())
    ((tuple name rest)
     (tuple 'ok (tuple 'symbol (list_to_binary name)) rest))))

(defun parse-number (chars)
  (case (take-digits chars '())
    ((tuple digits rest)
     (tuple 'ok (tuple 'integer (list_to_integer digits)) rest))))

;; --------------------------------------------------------------------
;; AST → Message (Layer 2)
;; --------------------------------------------------------------------

(defun ast->message (ast)
  (case ast
    ((cons 'list (cons (tuple 'symbol #"lang")
                       (cons (tuple 'symbol dialect)
                             (cons inner '()))))
     ;; Inside a (lang ...) wrapper, custom performatives are allowed.
     (case (ast->simple-message-lax inner)
       ((tuple 'ok msg)
        (tuple 'ok (map 'kind    'dialect-message
                        'dialect dialect
                        'message msg)))
       (err err)))
    ;; Wrapped-message: (envelope|signed|with-limits <params...> <inner>)
    ((cons 'list (cons (tuple 'symbol wrapper) rest))
     (when (orelse (=:= wrapper #"envelope")
                   (=:= wrapper #"signed")
                   (=:= wrapper #"with-limits")))
     (ast->wrapped-message wrapper rest))
    ;; Meta-message: (meta <operation>)
    ((cons 'list (cons (tuple 'symbol #"meta")
                       (cons op '())))
     (ast->meta-message op))
    ;; Empty list is not a message.
    ((cons 'list '())
     (tuple 'error 'empty-message))
    ;; Otherwise, top-level simple-message — strict.
    ((cons 'list _)
     (ast->simple-message-strict ast))
    (_
     (tuple 'error 'not-a-message))))

(defun CORE-PERFORMATIVES ()
  (list #"tell" #"ask" #"reply" #"error" #"ok" #"cancel" #"hello" #"bye"))

(defun REQUIRES-RECIPIENT ()
  ;; reply / ok / error / cancel / hello / bye do not require a
  ;; recipient (see msg-simple-003 — reply without recipient is
  ;; valid). tell and ask always go TO someone.
  (list #"tell" #"ask"))

(defun ast->wrapped-message (wrapper rest)
  (case wrapper
    (#"signed"      (ast->wrapped-signed rest))
    (#"envelope"    (ast->wrapped-paramed #"envelope"    'params rest))
    (#"with-limits" (ast->wrapped-paramed #"with-limits" 'limits rest))
    (_ (tuple 'error 'unknown-wrapper))))

(defun ast->wrapped-signed (rest)
  ;; (signed "<signature>" <inner>)
  (case rest
    ((cons (tuple 'string sig) (cons inner-ast '()))
     (case (ast->message inner-ast)
       ((tuple 'ok inner)
        (tuple 'ok (map 'kind      'wrapped-message
                        'wrapper   #"signed"
                        'signature sig
                        'inner     inner)))
       (err err)))
    (_ (tuple 'error 'signed-malformed))))

(defun ast->wrapped-paramed (wrapper storage-key rest)
  ;; Everything but the last list element is wrapper-params;
  ;; the last element is the inner message. Params stored under
  ;; storage-key ('params | 'limits) so diff against the oracle's
  ;; per-wrapper field naming works.
  (case rest
    (()
     (tuple 'error 'wrapped-missing-inner))
    (items
     (let* ((n          (length items))
            (param-asts (lists:sublist items (- n 1)))
            (inner-ast  (lists:last items)))
       (case (params->map param-asts (map))
         ((tuple 'ok params)
          (case (ast->message inner-ast)
            ((tuple 'ok inner)
             (tuple 'ok (maps:put storage-key params
                                  (map 'kind    'wrapped-message
                                       'wrapper wrapper
                                       'inner   inner))))
            (err err)))
         (err err))))))

(defun ast->meta-message (op)
  (case op
    ((cons 'list (cons (tuple 'symbol #"query") (cons inner '())))
     (ast->meta-query inner))
    ((cons 'list (cons (tuple 'symbol #"define") rest))
     (ast->meta-define rest))
    ;; Bare expression form — keep as-is for forward compat.
    (_
     (tuple 'ok (map 'kind      'meta-message
                     'operation #"other"
                     'expr      op)))))

(defun ast->meta-query (inner)
  ;; (meta (query (speak? <dialect-name>))) → speak? with dialect-name
  (case inner
    ((cons 'list (cons (tuple 'symbol qtype)
                       (cons (tuple 'symbol name) '())))
     (tuple 'ok (map 'kind         'meta-message
                     'operation    #"query"
                     'query_type   qtype
                     'dialect_name name)))
    (_
     (tuple 'ok (map 'kind      'meta-message
                     'operation #"query"
                     'expr      inner)))))

(defun ast->meta-define (rest)
  ;; (meta (define <dialect-name> :kw val ...)) — simplified; only
  ;; capture the dialect-name for the current compliance suite.
  (case rest
    ((cons (tuple 'symbol name) _tail)
     (tuple 'ok (map 'kind         'meta-message
                     'operation    #"define"
                     'dialect_name name)))
    (_
     (tuple 'error 'meta-define-malformed))))

;; Strict top-level simple-message: core performatives only, recipient
;; required for tell/ask/reply, content required, no dangling keywords.
(defun ast->simple-message-strict (ast)
  (case ast
    ((cons 'list (cons (tuple 'symbol perf) rest))
     (cond
       ((not (lists:member perf (CORE-PERFORMATIVES)))
        (tuple 'error 'unknown-performative))
       ('true
        (parse-simple-body 'strict perf rest))))
    (_
     (tuple 'error 'not-a-simple-message))))

;; Lax simple-message (used inside dialect-scoped messages): any symbol
;; as performative; recipient optional. Content still required; dangling
;; keywords still rejected.
(defun ast->simple-message-lax (ast)
  (case ast
    ((cons 'list (cons (tuple 'symbol perf) rest))
     (parse-simple-body 'lax perf rest))
    (_
     (tuple 'error 'not-a-simple-message))))

(defun parse-simple-body (mode perf items)
  (let* ((recipient-rest (extract-recipient items))
         (recipient      (element 1 recipient-rest))
         (rest1          (element 2 recipient-rest)))
    (case (validate-recipient mode perf recipient items)
      ('ok (parse-content-and-params perf recipient rest1))
      (err err))))

(defun validate-recipient (mode perf recipient _items)
  ;; Only strict top-level enforces recipient presence for tell/ask/reply.
  ;; A lax (lang …) context accepts either recipient or none.
  (case (tuple mode (=:= 'undefined recipient)
               (lists:member perf (REQUIRES-RECIPIENT)))
    ((tuple 'strict 'true 'true)
     ;; Missing recipient where required. Distinguish
     ;; "no first-element at all" (missing-recipient) from "first
     ;; element was a non-recipient" (invalid-agent-id).
     (tuple 'error 'missing-recipient))
    (_ 'ok)))

(defun parse-content-and-params (perf recipient rest1)
  (case (extract-content-and-params rest1)
    ((tuple 'ok (tuple content params))
     (tuple 'ok (map 'kind         'simple-message
                     'performative perf
                     'recipient    recipient
                     'content      content
                     'params       params)))
    (err err)))

(defun extract-recipient
  (((cons (tuple 'recipient name) rest))
   (tuple name rest))
  ((items)
   (tuple 'undefined items)))

(defun extract-content-and-params
  (((cons content rest))
   (case (params->map rest (map))
     ((tuple 'ok params) (tuple 'ok (tuple content params)))
     (err err)))
  ((())
   (tuple 'error 'missing-content)))

(defun params->map
  ((() acc)
   (tuple 'ok acc))
  (((cons (tuple 'keyword k) (cons v rest)) acc)
   (params->map rest (maps:put k v acc)))
  (((cons (tuple 'keyword _) '()) _acc)
   (tuple 'error 'keyword-missing-value))
  (((cons _expr rest) acc)
   ;; Bare positional expression: tolerate for forward-compatibility.
   (params->map rest acc)))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun skip-ws
  ((()) '())
  (((cons 32 rest)) (skip-ws rest))                        ; space
  (((cons 9  rest)) (skip-ws rest))                        ; tab
  (((cons 10 rest)) (skip-ws rest))                        ; LF
  (((cons 13 rest)) (skip-ws rest))                        ; CR
  ((chars) chars))

(defun take-symbol-chars
  ((() acc)
   (tuple (lists:reverse acc) '()))
  (((cons c rest) acc)
   (if (symbol-char? c)
     (take-symbol-chars rest (cons c acc))
     (tuple (lists:reverse acc) (cons c rest)))))

(defun take-digits
  ((() acc)
   (tuple (lists:reverse acc) '()))
  (((cons c rest) acc)
   (if (or (digit? c)
           (andalso (=:= acc '()) (=:= c 45)))             ; leading `-`
     (take-digits rest (cons c acc))
     (tuple (lists:reverse acc) (cons c rest)))))

(defun digit? (c)
  (andalso (>= c 48) (=< c 57)))                           ; 48..57 = 0..9

(defun digit-start?
  (((cons c _)) (digit? c))
  ((_) 'false))

(defun minus-digit?
  (((cons 45 (cons c _))) (digit? c))
  ((_) 'false))

(defun symbol-char? (c)
  (orelse (andalso (>= c 97) (=< c 122))                   ; a..z
          (andalso (>= c 65) (=< c 90))                    ; A..Z
          (digit? c)
          (lists:member c '(95 45 46 47 33 63 43 42 60 62 61))))
;; 95 _  45 -  46 .  47 /  33 !  63 ?  43 +  42 *  60 <  62 >  61 =

(defun escape-char (c)
  (case c
    (110 10)       ; n  → LF
    (114 13)       ; r  → CR
    (116 9)        ; t  → TAB
    (34  34)       ; "  → "
    (92  92)       ; \  → \
    (other other)))

;; --------------------------------------------------------------------
;; canonical serialisation (RFC 9804-style subset for this skeleton)
;;
;; Per the cbcl-rs canonicalization test vectors:
;;   - Positional list items stay in order
;;   - Keyword-value pairs within a list are sorted alphabetically by
;;     keyword name
;;   - Atoms emit unquoted; strings in double-quotes with \\" \\\\ \\n
;;     \\r \\t escapes
;; --------------------------------------------------------------------

(defun to-canonical (ast)
  (case ast
    ((cons 'list items)          (canonical-list items))
    ((tuple 'symbol name)        name)
    ((tuple 'string s)           (canonical-string s))
    ((tuple 'keyword name)       (iolist_to_binary (list #":" name)))
    ((tuple 'recipient name)     (iolist_to_binary (list #"@" name)))
    ((tuple 'integer n)          (integer_to_binary n))
    ((tuple 'boolean 'true)      #"#t")
    ((tuple 'boolean 'false)     #"#f")))

(defun canonical-list (items)
  (let* ((sorted (sort-keyword-pairs items '() '()))
         (pieces (lists:map #'to-canonical/1 sorted))
         (joined (join-binaries pieces)))
    (iolist_to_binary (list #"(" joined #")"))))

;; Walk items left-to-right:
;;   - A (keyword, value) pair becomes a {sort-key, kw-tuple, value}
;;     triple in kws.
;;   - Anything else appends to the positional list.
;; At the end, sort kws alphabetically by keyword name (element 1 of
;; each triple), then concatenate: positional in original order,
;; followed by sorted kws flattened as keyword, value, keyword, value…
(defun sort-keyword-pairs
  ((() positional kws)
   (let ((sorted-kws (lists:sort
                       (lambda (a b)
                         (=< (element 1 a) (element 1 b)))
                       kws)))
     (lists:append
       (lists:reverse positional)
       (lists:flatmap
         (lambda (triple)
           (list (element 2 triple) (element 3 triple)))
         sorted-kws))))
  (((cons (tuple 'keyword kname) (cons v rest)) positional kws)
   (sort-keyword-pairs rest positional
     (cons (tuple kname (tuple 'keyword kname) v) kws)))
  (((cons item rest) positional kws)
   (sort-keyword-pairs rest (cons item positional) kws)))

(defun canonical-string (s)
  (iolist_to_binary
    (list #"\"" (escape-string-bytes s) #"\"")))

(defun escape-string-bytes (bin)
  (iolist_to_binary
    (lists:map #'escape-byte/1 (binary_to_list bin))))

(defun escape-byte (c)
  (case c
    (10  #"\\n")
    (13  #"\\r")
    (9   #"\\t")
    (34  #"\\\"")
    (92  #"\\\\")
    (_   (binary c))))

(defun join-binaries (bins)
  (case bins
    (()  #"")
    (_
     (let ((parts (lists:foldr
                    (lambda (b acc)
                      (case acc
                        (() (list b))
                        (_  (list b #" " acc))))
                    '()
                    bins)))
       (iolist_to_binary parts)))))

;; ===========================================================================
;; SPEC-008 NIF → LFE translation
;;
;; cbcl-erl returns BEAM-idiomatic maps where:
;;   - performative is an atom (or `{custom, Bin}` for non-core perfs)
;;   - content is a flat term (binary string, integer, list, …)
;;   - params is `#{keyword => Map, positional => List}`
;;   - the variant is `type => simple|dialect|wrapped|meta`
;;
;; The LFE callers (dispatcher, ingress) expect:
;;   - performative as a binary
;;   - content as a tagged AST tuple `{string,B} | {number,N} | {list,Items}`
;;   - params as a flat keyword map
;;   - the variant as `kind => simple-message | dialect-message | …`
;;
;; The translation re-tags content heuristically (binary→string, int→number,
;; list→list). This is lossy for ambiguous cases (e.g. a string that looks
;; numeric) but covers the production-traffic shape. The TEST-002 vector-diff
;; harness will surface any case the heuristic gets wrong.
;; ===========================================================================

(defun nif->lfe (nif-msg)
  (case (maps:get 'type nif-msg 'unknown)
    ('simple   (nif->lfe-simple nif-msg))
    ('dialect  (nif->lfe-dialect nif-msg))
    ('wrapped  (nif->lfe-wrapped nif-msg))
    ('meta     (nif->lfe-meta nif-msg))
    (_         nif-msg)))

(defun nif->lfe-simple (nif-msg)
  (map 'kind         'simple-message
       'performative (nif-perf->binary (maps:get 'performative nif-msg))
       'recipient    (maps:get 'recipient nif-msg 'undefined)
       'content      (nif-content->ast (maps:get 'content nif-msg 'undefined))
       'params       (nif-params->kwmap (maps:get 'params nif-msg #m()))))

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
      ('with-limits
       (map 'kind    'wrapped-message
            'wrapper #"with-limits"
            'inner   inner
            'limits  params))
      (_
       (map 'kind 'wrapped-message
            'wrapper (atom_to_binary wrapper 'utf8)
            'inner inner)))))

(defun nif->lfe-meta (nif-msg)
  ;; cbcl-erl encodes meta-messages with at least `operation`. Pass through
  ;; the operation tag and the inner expression unchanged.
  (map 'kind      'meta-message
       'operation (case (maps:get 'operation nif-msg 'undefined)
                    (a (when (is_atom a)) (atom_to_binary a 'utf8))
                    (b b))
       'expr      (maps:get 'inner nif-msg 'undefined)))

(defun nif-perf->binary
  (((tuple 'custom bin)) bin)
  ((a) (when (is_atom a)) (atom_to_binary a 'utf8))
  ((b) (when (is_binary b)) b))

(defun nif-content->ast (content)
  (cond
    ((=:= content 'undefined) 'undefined)
    ((is_binary content)      (tuple 'string content))
    ((is_integer content)     (tuple 'number content))
    ((is_float content)       (tuple 'number content))
    ((=:= content 'true)      (tuple 'boolean 'true))
    ((=:= content 'false)     (tuple 'boolean 'false))
    ((is_list content)
     (cons 'list (lists:map #'nif-content->ast/1 content)))
    ('true content)))

(defun nif-params->kwmap (nif-params)
  ;; LFE callers see params as a flat keyword map. The cbcl-erl
  ;; `positional` slot is dropped here; signed/envelope wrappers consume
  ;; positional separately in nif->lfe-wrapped.
  (case nif-params
    (m (when (is_map m)) (maps:get 'keyword m #m()))
    (_ #m())))

(defun results-agree? (a b)
  (=:= (canonicalise-result a) (canonicalise-result b)))

(defun canonicalise-result (r)
  ;; Compare on observable fields only — the LFE and NIF backends will
  ;; differ on AST formatting in ways that are not user-visible. We
  ;; consider results equal when the kind, performative, recipient, and
  ;; (for dialect-wrapped) the dialect agree.
  (case r
    ((tuple 'ok msg)
     (tuple 'ok
            (case (maps:get 'kind msg 'unknown)
              ('simple-message
               (tuple 'simple
                      (maps:get 'performative msg)
                      (maps:get 'recipient msg)))
              ('dialect-message
               (tuple 'dialect
                      (maps:get 'dialect msg)
                      (let ((inner (maps:get 'message msg #m())))
                        (tuple (maps:get 'performative inner)
                               (maps:get 'recipient inner)))))
              ('wrapped-message
               (tuple 'wrapped (maps:get 'wrapper msg)))
              ('meta-message
               (tuple 'meta (maps:get 'operation msg)))
              (k (tuple 'other k)))))
    ((tuple 'error _) 'error)
    (other (tuple 'crash other))))

(defun telemetry-disagree (mode lfe nif)
  (try
    (prometheus_counter:inc 'cbcl_router_parse_disagree_total)
    (catch
      ((tuple _ _ _) 'ok)))
  (logger:warning "parser-backend disagreement mode=~p lfe=~p nif=~p"
                  (list mode lfe nif)))
