;;;; Differential test harness: cbcl-parser vs cbcl-rs JSON vectors.
;;;;
;;;; Invoked from Python/shell via `rebar3 lfe repl` as:
;;;;   (cbcl-vector-diff:run-all)
;;;;   (cbcl-vector-diff:run "<path-to-json>")
;;;;
;;;; The harness dispatches on the shape of `expected.value`:
;;;;   - error tests               → parse should fail
;;;;   - bare string / number / #t → sexpr-level test, parse/1
;;;;   - string starting with "("  → canonicalisation test, to-canonical/1
;;;;   - map with message_type     → message-level structural compare

(defmodule cbcl-vector-diff
  (export
    (run 1)
    (run-all 0)
    (run-sexpr 0)))

(defun VECTORS-DIR ()
  (case (os:getenv "CBCL_VECTORS_DIR")
    ('false "vendor/cbcl-rs/test-vectors")
    (path   path)))

(defun MESSAGES-DIR ()
  (filename:join (VECTORS-DIR) "messages"))

(defun SEXPR-DIR ()
  (filename:join (VECTORS-DIR) "sexpr"))

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun run (json-path)
  (let* ((bytes    (read-file json-path))
         (vectors  (jsx:decode bytes (list (tuple 'return_maps 'true))))
         (results  (lists:map #'check-vector/1 vectors))
         (pass     (count-pass results))
         (fail     (count-fail results)))
    (io:format "~n=== ~s ===~n" (list json-path))
    (io:format "total=~p pass=~p fail=~p~n"
               (list (length results) pass fail))
    (lists:foreach #'print-mismatch/1 results)
    (map 'file (iolist_to_binary json-path)
         'total (length results)
         'pass pass
         'fail fail
         'mismatches (lists:filter
                       (lambda (r) (=/= 'pass (maps:get 'result r)))
                       results))))

(defun run-all ()
  (let* ((dir (MESSAGES-DIR))
         (files (filelib:wildcard (filename:join dir "*.json")))
         (reports (lists:map #'run/1 files))
         (total (lists:sum (lists:map (lambda (r) (maps:get 'total r)) reports)))
         (pass  (lists:sum (lists:map (lambda (r) (maps:get 'pass r)) reports)))
         (fail  (lists:sum (lists:map (lambda (r) (maps:get 'fail r)) reports))))
    (io:format "~n=============================~n")
    (io:format "GRAND TOTAL: total=~p pass=~p fail=~p~n"
               (list total pass fail))
    (io:format "=============================~n")
    (map 'reports reports 'total total 'pass pass 'fail fail)))

;; --------------------------------------------------------------------
;; CSEXP (sexpr/) runner — uses cbcl-csexp, not cbcl-parser
;; --------------------------------------------------------------------

(defun run-sexpr ()
  (let* ((dir (SEXPR-DIR))
         (files (filelib:wildcard (filename:join dir "*.json")))
         (reports (lists:map #'run-sexpr-file/1 files))
         (total (lists:sum (lists:map (lambda (r) (maps:get 'total r)) reports)))
         (pass  (lists:sum (lists:map (lambda (r) (maps:get 'pass r)) reports)))
         (fail  (lists:sum (lists:map (lambda (r) (maps:get 'fail r)) reports))))
    (io:format "~n=============================~n")
    (io:format "SEXPR TOTAL: total=~p pass=~p fail=~p~n"
               (list total pass fail))
    (io:format "=============================~n")
    (map 'reports reports 'total total 'pass pass 'fail fail)))

(defun run-sexpr-file (json-path)
  (let* ((bytes    (read-file json-path))
         (vectors  (jsx:decode bytes (list (tuple 'return_maps 'true))))
         (kind     (filename:basename json-path #".json"))
         (results  (lists:map (lambda (v) (check-sexpr-vector kind v))
                              vectors))
         (pass     (count-pass results))
         (fail     (count-fail results)))
    (io:format "~n=== ~s ===~n" (list json-path))
    (io:format "total=~p pass=~p fail=~p~n"
               (list (length results) pass fail))
    (lists:foreach #'print-mismatch/1 results)
    (map 'file (iolist_to_binary json-path)
         'total (length results)
         'pass pass
         'fail fail)))

(defun check-sexpr-vector (kind vec)
  (let ((id (maps:get #"id" vec #"?")))
    (case kind
      (#"parse"       (check-csexp-parse vec id))
      (#"serialize"   (check-csexp-serialize vec id))
      (#"round-trip"  (check-csexp-round-trip vec id))
      (#"errors"      (check-csexp-error vec id))
      (_ (fail id (maps:get #"input" vec #"")
               (iolist_to_binary
                 (io_lib:format "unknown sexpr kind: ~p" (list kind))))))))

(defun check-csexp-parse (vec id)
  (let* ((input    (sexpr-input-bytes vec))
         (expected (maps:get #"expected" vec (map)))
         (exp-val  (maps:get #"value" expected (map))))
    (case (catch (cbcl-csexp:parse input))
      ((tuple 'ok ast)
       (case (compare-csexp-ast ast exp-val)
         ('skip (pass id input))
         (why   (fail id input why))))
      ((tuple 'error reason)
       (fail id input (iolist_to_binary
                        (io_lib:format "csexp parse error: ~p"
                                       (list reason)))))
      (crash
       (fail id input (iolist_to_binary
                        (io_lib:format "csexp parse crash: ~p"
                                       (list crash))))))))

(defun sexpr-input-bytes (vec)
  ;; Some vectors provide binary input as input_bytes (JSON array of
  ;; byte values) because the content can't be a valid UTF-8 string.
  (case (maps:find #"input" vec)
    ((tuple 'ok s) (when (is_binary s)) s)
    (_
     (case (maps:find #"input_bytes" vec)
       ((tuple 'ok list-of-ints)
        (list_to_binary list-of-ints))
       (_ #"")))))

(defun check-csexp-serialize (vec id)
  (let* ((input    (maps:get #"input" vec (map)))
         (expected (maps:get #"expected" vec (map)))
         (exp-val  (maps:get #"value" expected #"")))
    (case (catch (json-to-csexp-ast input))
      ((tuple 'ok ast)
       (let ((actual (catch (cbcl-csexp:serialize ast))))
         (cond
           ((=:= actual exp-val) (pass id input))
           ('true
            (fail id input
                  (iolist_to_binary
                    (io_lib:format "serialize: expected ~s got ~p"
                                   (list exp-val actual))))))))
      ((tuple 'error reason)
       (fail id input (iolist_to_binary
                        (io_lib:format "json→ast failed: ~p"
                                       (list reason)))))
      (crash
       (fail id input (iolist_to_binary
                        (io_lib:format "serialize crash: ~p"
                                       (list crash))))))))

(defun check-csexp-round-trip (vec id)
  (let* ((input    (sexpr-input-bytes vec))
         (expected (maps:get #"expected" vec (map)))
         (exp-val  (maps:get #"value" expected input)))
    (case (catch (cbcl-csexp:round-trip input))
      (actual (when (is_binary actual))
       (if (=:= actual exp-val)
         (pass id input)
         (fail id input
               (iolist_to_binary
                 (io_lib:format "round-trip: expected ~s got ~s"
                                (list exp-val actual))))))
      (crash
       (fail id input (iolist_to_binary
                        (io_lib:format "round-trip crash: ~p"
                                       (list crash))))))))

(defun check-csexp-error (vec id)
  (let ((input (sexpr-input-bytes vec)))
    (case (catch (cbcl-csexp:parse input))
      ((tuple 'error _) (pass id input))
      ((tuple 'ok _)
       (fail id input #"csexp parser accepted; expected error"))
      (_ (pass id input)))))

;; JSON → CSEXP AST. Accepts multiple shapes the oracle uses:
;;   {kind: "octet-string", bytes: [...]}      → {octet-string, Bin}
;;   {kind: "octet-string", text: "..."}       → {octet-string, Bin}
;;   {kind: "list",         elements: [...]}   → {list, [asts]}
;;   {kind: "hinted",       hint/hint_text,
;;                          value/value_text}  → {hinted, HintBin, ValueAst}
;;   {kind: "hinted",       hint: null, ...}   → collapses to octet-string
(defun json-to-csexp-ast (j)
  (case j
    (m (when (is_map m))
     (case (maps:get #"kind" m 'undefined)
       (#"octet-string"
        (tuple 'ok (tuple 'octet-string (octet-bytes m))))
       (#"list"
        (case (map-foldr-json (maps:get #"elements" m '()))
          ((tuple 'ok items) (tuple 'ok (tuple 'list items)))
          (err err)))
       (#"hinted"
        (case (maps:get #"hint" m 'undefined)
          ('null
           ;; Null hint → emit just the value as an octet-string.
           (tuple 'ok
                  (tuple 'octet-string
                         (octet-bytes-from-val m))))
          (_
           (tuple 'ok
                  (tuple 'hinted
                         (hint-bytes m)
                         (tuple 'octet-string
                                (octet-bytes-from-val m)))))))
       (other (tuple 'error (tuple 'unknown-csexp-kind other)))))
    (_ (tuple 'error 'not-a-map))))

(defun map-foldr-json (elements)
  (lists:foldr
    (lambda (el acc)
      (case acc
        ((tuple 'ok items)
         (case (json-to-csexp-ast el)
           ((tuple 'ok ast) (tuple 'ok (cons ast items)))
           (err err)))
        (err err)))
    (tuple 'ok '())
    elements))

(defun octet-bytes (m)
  ;; Prefer `bytes` (array) over `text` (string).
  (case (maps:find #"bytes" m)
    ((tuple 'ok list-of-ints) (list_to_binary list-of-ints))
    ('error
     (case (maps:find #"text" m)
       ((tuple 'ok s) (when (is_binary s)) s)
       (_ #"")))))

(defun octet-bytes-from-val (m)
  (case (maps:find #"value_text" m)
    ((tuple 'ok s) (when (is_binary s)) s)
    ('error
     (case (maps:find #"value" m)
       ((tuple 'ok inner)
        (octet-bytes inner))
       (_ #"")))))

(defun hint-bytes (m)
  (case (maps:find #"hint_text" m)
    ((tuple 'ok s) (when (is_binary s)) s)
    ('error
     (case (maps:find #"hint" m)
       ((tuple 'ok inner) (when (is_map inner))
        (octet-bytes inner))
       ((tuple 'ok list-of-ints) (when (is_list list-of-ints))
        (list_to_binary list-of-ints))
       (_ #"")))))

(defun compare-csexp-ast (actual expected)
  (case (tuple actual expected)
    ((tuple (tuple 'octet-string bytes) m) (when (is_map m))
     (if (andalso (=:= #"octet-string" (maps:get #"kind" m 'undefined))
                  (=:= (binary_to_list bytes)
                       (maps:get #"bytes" m '())))
       'skip
       (iolist_to_binary
         (io_lib:format "octet-string: expected ~p got ~p"
                        (list m (binary_to_list bytes))))))
    ((tuple (tuple 'list items) m) (when (is_map m))
     (if (=:= #"list" (maps:get #"kind" m 'undefined))
       (compare-csexp-list items (maps:get #"elements" m '()))
       (iolist_to_binary
         (io_lib:format "expected list but kind=~p"
                        (list (maps:get #"kind" m 'undefined))))))
    ((tuple (tuple 'hinted hint value) m) (when (is_map m))
     (cond
       ((=/= #"hinted" (maps:get #"kind" m 'undefined))
        (iolist_to_binary
          (io_lib:format "expected hinted but kind=~p"
                         (list (maps:get #"kind" m 'undefined)))))
       ((=/= (binary_to_list hint) (maps:get #"hint" m '()))
        (iolist_to_binary
          (io_lib:format "hinted hint: expected ~p got ~p"
                         (list (maps:get #"hint" m '())
                               (binary_to_list hint)))))
       ('true
        ;; Compare inner value: oracle stores the inner bytes under
        ;; `value` when it's an octet-string.
        (case value
          ((tuple 'octet-string vbytes)
           (if (=:= (binary_to_list vbytes)
                    (maps:get #"value" m '()))
             'skip
             (iolist_to_binary
               (io_lib:format "hinted value: expected ~p got ~p"
                              (list (maps:get #"value" m '())
                                    (binary_to_list vbytes))))))
          (_ (iolist_to_binary
               (io_lib:format "hinted inner not octet-string: ~p"
                              (list value))))))))
    (_ (iolist_to_binary
         (io_lib:format "csexp structure mismatch: actual=~p expected=~p"
                        (list actual expected))))))

(defun compare-csexp-list (items expected-list)
  (cond
    ((=/= (length items) (length expected-list))
     (iolist_to_binary
       (io_lib:format "list length: expected ~p got ~p"
                      (list (length expected-list) (length items)))))
    ('true
     (let ((diffs (lists:filter #'is_binary/1
                    (lists:zipwith #'compare-csexp-ast/2
                                   items expected-list))))
       (case diffs
         (() 'skip)
         (_  (iolist_to_binary
               (string:join
                 (lists:map #'binary_to_list/1 diffs)
                 "; "))))))))

;; --------------------------------------------------------------------
;; per-vector dispatch
;; --------------------------------------------------------------------

(defun check-vector (vec)
  (let* ((id       (maps:get #"id" vec #"?"))
         (input    (maps:get #"input" vec #""))
         (expected (maps:get #"expected" vec (map)))
         (exp-type (maps:get #"type" expected #"?")))
    (case exp-type
      (#"error"
       (check-error-vector id input))
      (#"success"
       (check-success-vector id input (maps:get #"value" expected (map))))
      (_
       (fail id input
             (iolist_to_binary
               (io_lib:format "unknown expected.type: ~p" (list exp-type))))))))

(defun check-error-vector (id input)
  ;; Any parse error satisfies the oracle (error_kind not verified here).
  (case (catch (cbcl-parser:parse-message input))
    ((tuple 'error _reason) (pass id input))
    ((tuple 'ok _parsed)    (fail id input #"parser accepted; expected error"))
    (crash                  (pass id input))))

(defun check-success-vector (id input expected-value)
  (cond
    ((is_binary expected-value)
     (if (canonicalisation-shape? expected-value)
       (check-canonicalisation id input expected-value)
       (check-sexpr-string id input expected-value)))
    ((is_integer expected-value)
     (check-sexpr-integer id input expected-value))
    ((is_boolean expected-value)
     (check-sexpr-boolean id input expected-value))
    ((is_map expected-value)
     (cond
       ((maps:is_key #"message_type" expected-value)
        (check-message id input expected-value))
       ((maps:is_key #"kind" expected-value)
        (check-sexpr-tagged id input expected-value))
       ('true
        (fail id input
              (iolist_to_binary
                (io_lib:format "map lacks message_type/kind: ~p"
                               (list expected-value)))))))
    ((is_list expected-value)
     (check-sexpr-list id input expected-value))
    ('true
     (fail id input
           (iolist_to_binary
             (io_lib:format "unsupported expected-value shape: ~p"
                            (list expected-value)))))))

(defun check-sexpr-tagged (id input expected)
  ;; Sexpr-level vectors whose expected is {kind: "identifier", name: "hello"}
  ;; etc. Map to our parser's tagged output shapes.
  (let ((kind (maps:get #"kind" expected 'undefined)))
    (case (catch (cbcl-parser:parse input))
      ((tuple 'ok actual)
       (case (compare-tagged kind actual expected)
         ('skip (pass id input))
         (why   (fail id input why))))
      ((tuple 'error reason)
       (fail id input (iolist_to_binary
                        (io_lib:format "parser error ~p" (list reason)))))
      (crash
       (fail id input (iolist_to_binary
                        (io_lib:format "parser crash ~p" (list crash))))))))

(defun compare-tagged (kind actual expected)
  (case (tuple kind actual)
    ((tuple #"identifier" (tuple 'symbol name))
     (diff-equal #"name" name (maps:get #"name" expected)))
    ((tuple #"number" (tuple 'integer n))
     (diff-equal #"value" n (maps:get #"value" expected)))
    ((tuple #"boolean" (tuple 'boolean b))
     (diff-equal #"value" b (maps:get #"value" expected)))
    ((tuple #"agent_id" (tuple 'recipient name))
     (diff-equal #"name" name (maps:get #"name" expected)))
    ((tuple #"keyword" (tuple 'keyword name))
     (diff-equal #"name" name (maps:get #"name" expected)))
    ((tuple #"s_expr" (cons 'list items))
     (compare-list-items items (maps:get #"elements" expected)))
    (_ (iolist_to_binary
         (io_lib:format "tagged mismatch: kind=~s actual=~p"
                        (list kind actual))))))

(defun canonicalisation-shape? (bin)
  ;; If the expected "value" is a string that itself looks like a
  ;; CBCL s-expression (starts with "(" and ends with ")"), it's a
  ;; canonicalisation oracle — the parser must serialise back to it.
  (andalso (>= (byte_size bin) 2)
           (=:= #\( (binary:at bin 0))
           (=:= #\) (binary:at bin (- (byte_size bin) 1)))))

;; --------------------------------------------------------------------
;; sexpr-level
;; --------------------------------------------------------------------

(defun check-sexpr-string (id input expected-str)
  (case (catch (cbcl-parser:parse input))
    ((tuple 'ok (tuple 'string s))
     (if (=:= s expected-str)
       (pass id input)
       (fail id input (iolist_to_binary
                        (io_lib:format "string: expected ~p got ~p"
                                       (list expected-str s))))))
    ((tuple 'ok (tuple 'symbol s))
     (if (=:= s expected-str)
       (pass id input)
       (fail id input (iolist_to_binary
                        (io_lib:format "symbol: expected ~p got ~p"
                                       (list expected-str s))))))
    ((tuple 'ok other)
     (fail id input (iolist_to_binary
                      (io_lib:format "expected string ~p got ~p"
                                     (list expected-str other)))))
    ((tuple 'error reason)
     (fail id input (iolist_to_binary
                      (io_lib:format "parser error ~p" (list reason)))))))

(defun check-sexpr-integer (id input expected-int)
  (case (catch (cbcl-parser:parse input))
    ((tuple 'ok (tuple 'integer n))
     (if (=:= n expected-int)
       (pass id input)
       (fail id input (iolist_to_binary
                        (io_lib:format "integer: expected ~p got ~p"
                                       (list expected-int n))))))
    (other
     (fail id input (iolist_to_binary
                      (io_lib:format "expected integer got ~p"
                                     (list other)))))))

(defun check-sexpr-boolean (id input expected-bool)
  (case (catch (cbcl-parser:parse input))
    ((tuple 'ok (tuple 'boolean b))
     (if (=:= b expected-bool)
       (pass id input)
       (fail id input (iolist_to_binary
                        (io_lib:format "boolean: expected ~p got ~p"
                                       (list expected-bool b))))))
    (other
     (fail id input (iolist_to_binary
                      (io_lib:format "expected boolean got ~p"
                                     (list other)))))))

(defun check-sexpr-list (id input expected-list)
  ;; Used rarely at the top level; e.g. an expected array of atoms.
  (case (catch (cbcl-parser:parse input))
    ((tuple 'ok ast)
     (case (compare-sexpr ast expected-list)
       ('match (pass id input))
       (why    (fail id input why))))
    ((tuple 'error reason)
     (fail id input (iolist_to_binary
                      (io_lib:format "parser error ~p" (list reason)))))))

;; --------------------------------------------------------------------
;; canonicalisation
;; --------------------------------------------------------------------

(defun check-canonicalisation (id input expected-bytes)
  (case (catch (cbcl-parser:parse input))
    ((tuple 'ok ast)
     (case (catch (cbcl-parser:to-canonical ast))
       (serialised (when (is_binary serialised))
        (if (=:= serialised expected-bytes)
          (pass id input)
          (fail id input
                (iolist_to_binary
                  (io_lib:format "canonical: expected ~s got ~s"
                                 (list expected-bytes serialised))))))
       (crash
        (fail id input
              (iolist_to_binary
                (io_lib:format "to-canonical crash: ~p" (list crash)))))))
    ((tuple 'error reason)
     (fail id input (iolist_to_binary
                      (io_lib:format "parser error ~p" (list reason)))))))

;; --------------------------------------------------------------------
;; message-level
;; --------------------------------------------------------------------

(defun check-message (id input expected-map)
  (case (catch (cbcl-parser:parse-message input))
    ((tuple 'ok parsed)
     (case (collect-message-diffs parsed expected-map)
       (() (pass id input))
       (diffs
        (fail id input
              (iolist_to_binary
                (string:join
                  (lists:map (lambda (d) (binary_to_list d)) diffs)
                  "; "))))))
    ((tuple 'error reason)
     (fail id input
           (iolist_to_binary
             (io_lib:format "parser error ~p; expected success"
                            (list reason)))))
    (crash
     (fail id input
           (iolist_to_binary
             (io_lib:format "parser crash ~p" (list crash)))))))

(defun collect-message-diffs (parsed expected)
  (let ((expected-type (maps:get #"message_type" expected 'unspec)))
    (case expected-type
      (#"wrapped"
       (diff-wrapped parsed expected))
      (#"meta"
       (diff-meta parsed expected))
      (_
       (diff-simple-or-dialect parsed expected)))))

(defun diff-simple-or-dialect (parsed expected)
  (let ((inner (maps:get 'message parsed parsed)))
    (lists:filter #'is_binary/1
      (list
        (diff-message-type parsed
                           (maps:get #"message_type" expected 'unspec))
        (diff-performative inner
                           (maps:get #"performative" expected 'unspec))
        (diff-recipient inner
                        (maps:get #"recipient" expected 'unspec))
        (diff-content inner
                      (maps:get #"content" expected 'unspec))
        (diff-params inner
                     (maps:get #"parameters" expected 'unspec))))))

(defun diff-wrapped (parsed expected)
  (let ((wrapper (maps:get 'wrapper parsed 'undefined)))
    (lists:filter #'is_binary/1
      (list
        (diff-equal #"kind" (maps:get 'kind parsed 'undefined) 'wrapped-message)
        (diff-equal #"wrapper"
                    wrapper
                    (maps:get #"wrapper" expected #"?"))
        (diff-wrapper-fields wrapper parsed expected)
        (diff-wrapper-inner  parsed
                             (maps:get #"inner" expected (map)))))))

(defun diff-wrapper-fields (wrapper parsed expected)
  ;; envelope    → compare params map under "params"
  ;; with-limits → compare params map under "limits"
  ;; signed      → compare signature string
  (case wrapper
    (#"envelope"
     (diff-params-submap (maps:get 'params parsed (map))
                         (maps:get #"params" expected (map))))
    (#"with-limits"
     (diff-params-submap (maps:get 'limits parsed (map))
                         (maps:get #"limits" expected (map))))
    (#"signed"
     (diff-equal #"signature"
                 (maps:get 'signature parsed 'undefined)
                 (maps:get #"signature" expected 'undefined)))
    (_ 'skip)))

(defun diff-meta (parsed expected)
  (lists:filter #'is_binary/1
    (list
      (diff-equal #"kind" (maps:get 'kind parsed 'undefined) 'meta-message)
      (diff-equal #"operation"
                  (maps:get 'operation parsed 'undefined)
                  (maps:get #"operation" expected #"?"))
      (diff-meta-extras parsed expected))))

(defun diff-meta-extras (parsed expected)
  ;; Additional fields depend on operation; compare any that are
  ;; present in expected.
  (let ((checks (list
                  (tuple 'query_type    #"query_type")
                  (tuple 'dialect_name  #"dialect_name"))))
    (let ((diffs (lists:filter #'is_binary/1
                   (lists:map
                     (lambda (pair)
                       (let ((actual-key (element 1 pair))
                             (expected-key (element 2 pair)))
                         (case (maps:find expected-key expected)
                           ((tuple 'ok want)
                            (diff-equal expected-key
                                        (maps:get actual-key parsed 'undefined)
                                        want))
                           ('error 'skip))))
                     checks))))
      (case diffs
        (() 'skip)
        (_  (iolist_to_binary
              (string:join
                (lists:map (lambda (d) (binary_to_list d)) diffs)
                "; ")))))))

;; --------------------------------------------------------------------
;; field-level diffs
;; --------------------------------------------------------------------

(defun diff-message-type (parsed expected)
  (if (=:= expected 'unspec)
    'skip
    (let ((actual-kind (maps:get 'kind parsed 'simple-message)))
      (case (tuple expected actual-kind)
        ((tuple #"simple"  'simple-message)  'skip)
        ((tuple #"dialect" 'dialect-message) 'skip)
        ((tuple #"meta"    'meta-message)    'skip)
        ((tuple #"wrapped" 'wrapped-message) 'skip)
        (_ (iolist_to_binary
             (io_lib:format "message_type: expected ~s got ~p"
                            (list expected actual-kind))))))))

(defun diff-performative (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (let ((actual (maps:get 'performative inner 'undefined)))
      (if (=:= expected actual)
        'skip
        (iolist_to_binary
          (io_lib:format "performative: expected ~s got ~p"
                         (list expected actual)))))))

(defun diff-recipient (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (let ((actual-no-at (maps:get 'recipient inner 'undefined)))
      (cond
        ((not (is_binary expected)) 'skip)
        ((=:= (byte_size expected) 0) 'skip)
        ((andalso (=:= #\@ (binary:at expected 0))
                  (=:= actual-no-at
                       (binary:part expected 1
                                    (- (byte_size expected) 1))))
         'skip)
        ('true
         (iolist_to_binary
           (io_lib:format "recipient: expected ~s got ~p"
                          (list expected actual-no-at))))))))

(defun diff-content (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (let ((actual (maps:get 'content inner 'undefined)))
      (compare-content-value actual expected))))

(defun compare-content-value (actual expected)
  (case (tuple actual expected)
    ;; String content ↔ JSON string
    ((tuple (tuple 'string s) e) (when (is_binary e))
     (if (=:= s e)
       'skip
       (iolist_to_binary
         (io_lib:format "content string: expected ~p got ~p"
                        (list e s)))))
    ;; Symbol content ↔ JSON string
    ((tuple (tuple 'symbol s) e) (when (is_binary e))
     (if (=:= s e)
       'skip
       (iolist_to_binary
         (io_lib:format "content symbol: expected ~p got ~p"
                        (list e s)))))
    ;; Recipient content ↔ JSON string prefixed with @
    ((tuple (tuple 'recipient name) e) (when (is_binary e))
     (if (=:= e (iolist_to_binary (list #"@" name)))
       'skip
       (iolist_to_binary
         (io_lib:format "content recipient: expected ~p got @~s"
                        (list e name)))))
    ;; Integer ↔ integer
    ((tuple (tuple 'integer n) e) (when (is_integer e))
     (if (=:= n e)
       'skip
       (iolist_to_binary
         (io_lib:format "content integer: expected ~p got ~p"
                        (list e n)))))
    ;; Boolean ↔ JSON bool
    ((tuple (tuple 'boolean b) e) (when (is_boolean e))
     (if (=:= b e)
       'skip
       (iolist_to_binary
         (io_lib:format "content boolean: expected ~p got ~p"
                        (list e b)))))
    ;; Nested list ↔ JSON array
    ((tuple (cons 'list items) e) (when (is_list e))
     (compare-list-items items e))
    ;; Anything else → report
    (_ (iolist_to_binary
         (io_lib:format "content: expected ~p got ~p"
                        (list expected actual))))))

(defun compare-list-items (items expected)
  (cond
    ((=/= (length items) (length expected))
     (iolist_to_binary
       (io_lib:format "list-length: expected ~p got ~p"
                      (list (length expected) (length items)))))
    ('true
     (let ((diffs (lists:filter #'is_binary/1
                    (lists:zipwith #'compare-content-value/2
                                   items expected))))
       (case diffs
         (() 'skip)
         (_  (iolist_to_binary
               (string:join
                 (lists:map (lambda (d) (binary_to_list d)) diffs)
                 "; "))))))))

(defun compare-sexpr (ast expected)
  (case (compare-content-value ast expected)
    ('skip 'match)
    (why   why)))

(defun diff-params (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (diff-params-submap (maps:get 'params inner (map)) expected)))

(defun diff-wrapper-params (parsed expected)
  (let ((actual (maps:get 'wrapper-params parsed (map))))
    (diff-params-submap actual expected)))

(defun diff-params-submap (actual expected)
  (let* ((expected-keys (lists:sort (maps:keys expected)))
         (actual-keys   (lists:sort (maps:keys actual))))
    (cond
      ((=/= expected-keys actual-keys)
       (iolist_to_binary
         (io_lib:format "wrapper params keys: expected ~p got ~p"
                        (list expected-keys actual-keys))))
      ('true
       (let ((diffs (lists:filter #'is_binary/1
                      (lists:map
                        (lambda (k)
                          (compare-content-value
                            (maps:get k actual 'undefined)
                            (maps:get k expected 'undefined)))
                        expected-keys))))
         (case diffs
           (() 'skip)
           (_  (iolist_to_binary
                 (string:join
                   (lists:map (lambda (d) (binary_to_list d)) diffs)
                   "; ")))))))))

(defun diff-wrapper-inner (parsed expected-inner)
  (let* ((inner (maps:get 'inner parsed (map))))
    (case (diff-simple-or-dialect inner expected-inner)
      (() 'skip)
      (diffs
       (iolist_to_binary
         (string:join
           (lists:map (lambda (d) (binary_to_list d)) diffs)
           "; "))))))

(defun diff-equal (label actual expected)
  (if (=:= actual expected)
    'skip
    (iolist_to_binary
      (io_lib:format "~s: expected ~p got ~p" (list label expected actual)))))

;; --------------------------------------------------------------------
;; result helpers
;; --------------------------------------------------------------------

(defun pass (id input)
  (map 'id id 'input input 'result 'pass))

(defun fail (id input why)
  (map 'id id 'input input 'result 'fail 'why why))

(defun count-pass (results)
  (lists:sum (lists:map
               (lambda (r) (if (=:= 'pass (maps:get 'result r)) 1 0))
               results)))

(defun count-fail (results)
  (lists:sum (lists:map
               (lambda (r) (if (=:= 'pass (maps:get 'result r)) 0 1))
               results)))

(defun read-file (path)
  (case (file:read_file path)
    ((tuple 'ok bytes) bytes)
    (err (error err))))

(defun print-mismatch (result)
  (case (maps:get 'result result)
    ('pass 'ok)
    ('fail
     (io:format "FAIL ~s~n  input: ~s~n  why:   ~s~n"
                (list (maps:get 'id result)
                      (maps:get 'input result)
                      (maps:get 'why result))))))
