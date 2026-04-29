;;;; cbcl-vector-diff: NIF conformance harness against
;;;; cbcl-rs/test-vectors/messages/.
;;;;
;;;; Originally a differential test harness for the in-tree LFE parser
;;;; vs cbcl-rs JSON vectors; now repurposed (SPEC-008 REQ-002) as a
;;;; conformance gate for the cbcl-erl NIF binding. Only the
;;;; message-level corpus matters — sexpr/dialects/r1-r4/pipeline
;;;; suites depended on the LFE parser's AST surface and were dropped
;;;; with REQ-006.
;;;;
;;;; Invoked from CI / scripts as:
;;;;   (cbcl-vector-diff:run-nif-conformance)   ; in a BEAM session
;;;; or via main/1 as an escript-style entry that halts non-zero on
;;;; any vector mismatch.

(defmodule cbcl-vector-diff
  (export
    (run 1)                  ; one JSON file, returns {file, total, pass, fail, mismatches}
    (run-all 0)              ; every messages/*.json
    (run-nif-conformance 0)  ; same as run-all + log header
    (main 1)))               ; escript entry; halt 0 / 1

(defun VECTORS-DIR ()
  (case (os:getenv "CBCL_VECTORS_DIR")
    ('false "vendor/cbcl-rs/test-vectors")
    (path   path)))

(defun MESSAGES-DIR ()
  (filename:join (VECTORS-DIR) "messages"))

;; --------------------------------------------------------------------
;; entry points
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

;; Files in messages/ that are message-binding-applicable. Two
;; siblings — strings.json and canonicalization.json — test the
;; underlying parser's sexpr-level / canonical-encoding behaviour,
;; which cbcl-rs covers in its own conformance suite. The BEAM
;; binding doesn't expose either surface, so we don't run them here.
(defun MESSAGE-LEVEL-FILES ()
  '("invalid.json" "lang.json" "meta.json" "simple.json" "wrapped.json"))

(defun run-all ()
  (let* ((dir     (MESSAGES-DIR))
         (files   (lists:map (lambda (f) (filename:join dir f))
                             (MESSAGE-LEVEL-FILES)))
         (reports (lists:map #'run/1 files))
         (total   (lists:sum (lists:map (lambda (r) (maps:get 'total r)) reports)))
         (pass    (lists:sum (lists:map (lambda (r) (maps:get 'pass r)) reports)))
         (fail    (lists:sum (lists:map (lambda (r) (maps:get 'fail r)) reports))))
    (io:format "~n=============================~n")
    (io:format "GRAND TOTAL: total=~p pass=~p fail=~p~n"
               (list total pass fail))
    (io:format "=============================~n")
    (map 'reports reports 'total total 'pass pass 'fail fail)))

(defun run-nif-conformance ()
  (let ((r (run-all)))
    (io:format "~nNIF CONFORMANCE: corpus=messages/ ~p~n" (list r))
    r))

(defun main (args)
  (let ((mode (case args
                ((cons "messages" _) 'messages)
                (_                   'messages))))
    (case mode
      ('messages
       (let ((r (run-nif-conformance)))
         (case (maps:get 'fail r 0)
           (0 (erlang:halt 0))
           (_ (erlang:halt 1))))))))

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
       (check-message-vector id input (maps:get #"value" expected (map))))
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

(defun check-message-vector (id input expected-value)
  ;; The messages/ corpus expects every success vector to carry
  ;; `message_type`. Any other shape is a vector-format error rather
  ;; than a parser error — fail loudly.
  (cond
    ((and (is_map expected-value)
          (maps:is_key #"message_type" expected-value))
     (check-message id input expected-value))
    ('true
     (fail id input
           (iolist_to_binary
             (io_lib:format "messages/ vector lacks message_type: ~p"
                            (list expected-value)))))))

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

;; --------------------------------------------------------------------
;; diff trees
;; --------------------------------------------------------------------

(defun collect-message-diffs (parsed expected)
  (let ((expected-type (maps:get #"message_type" expected 'unspec)))
    (case expected-type
      (#"wrapped" (diff-wrapped parsed expected))
      (#"meta"    (diff-meta parsed expected))
      (_          (diff-simple-or-dialect parsed expected)))))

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
  (let ((checks (list (tuple 'query_type   #"query_type")
                      (tuple 'dialect_name #"dialect_name"))))
    (let ((diffs (lists:filter #'is_binary/1
                   (lists:map
                     (lambda (pair)
                       (let ((actual-key   (element 1 pair))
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
    ((tuple (tuple 'string s) e) (when (is_binary e))
     (if (=:= s e)
       'skip
       (iolist_to_binary
         (io_lib:format "content string: expected ~p got ~p"
                        (list e s)))))
    ((tuple (tuple 'symbol s) e) (when (is_binary e))
     (if (=:= s e)
       'skip
       (iolist_to_binary
         (io_lib:format "content symbol: expected ~p got ~p"
                        (list e s)))))
    ((tuple (tuple 'recipient name) e) (when (is_binary e))
     (if (=:= e (iolist_to_binary (list #"@" name)))
       'skip
       (iolist_to_binary
         (io_lib:format "content recipient: expected ~p got @~s"
                        (list e name)))))
    ((tuple (tuple 'integer n) e) (when (is_integer e))
     (if (=:= n e)
       'skip
       (iolist_to_binary
         (io_lib:format "content integer: expected ~p got ~p"
                        (list e n)))))
    ((tuple (tuple 'boolean b) e) (when (is_boolean e))
     (if (=:= b e)
       'skip
       (iolist_to_binary
         (io_lib:format "content boolean: expected ~p got ~p"
                        (list e b)))))
    ((tuple (cons 'list items) e) (when (is_list e))
     (compare-list-items items e))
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

(defun diff-params (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (diff-params-submap (maps:get 'params inner (map)) expected)))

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
     (io:format "FAIL ~s~n  input: ~p~n  why:   ~s~n"
                (list (maps:get 'id result)
                      (maps:get 'input result)
                      (maps:get 'why result))))))
