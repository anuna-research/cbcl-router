;;;; Differential test harness: cbcl-parser vs cbcl-rs JSON vectors.
;;;;
;;;; Invoked from Python/shell via `rebar3 eunit` or directly from
;;;; the LFE REPL via (vector-diff-harness:run "<path-to-json>").
;;;;
;;;; For each vector we check:
;;;;   - parse success/error matches expected
;;;;   - for success: message_type, performative, recipient, content,
;;;;     and parameter keys match

(defmodule cbcl-vector-diff
  (export
    (run 1)        ; JsonPath -> #{total, pass, fail, mismatches}
    (run-all 0)))  ; -> same shape, all messages/*.json

(defun MESSAGES-DIR ()
  "/Users/anuna-02/Code/cbcl-rs/test-vectors/messages")

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun run (json-path)
  (let* ((bytes    (read-file json-path))
         (vectors  (jsx:decode bytes (list (tuple 'return_maps 'true))))
         (results  (lists:map #'check-vector/1 vectors))
         (pass     (lists:sum (lists:map (lambda (r) (if (=:= 'pass (maps:get 'result r)) 1 0)) results)))
         (fail     (lists:sum (lists:map (lambda (r) (if (=:= 'pass (maps:get 'result r)) 0 1)) results))))
    (io:format "~n=== ~s ===~n" (list json-path))
    (io:format "total=~p pass=~p fail=~p~n" (list (length results) pass fail))
    (lists:foreach #'print-mismatch/1 results)
    (map 'file (iolist_to_binary json-path)
         'total (length results)
         'pass pass
         'fail fail
         'mismatches (lists:filter (lambda (r) (=/= 'pass (maps:get 'result r))) results))))

(defun run-all ()
  (let* ((dir (MESSAGES-DIR))
         (files (filelib:wildcard (filename:join dir "*.json")))
         (reports (lists:map #'run/1 files))
         (total (lists:sum (lists:map (lambda (r) (maps:get 'total r)) reports)))
         (pass  (lists:sum (lists:map (lambda (r) (maps:get 'pass r)) reports)))
         (fail  (lists:sum (lists:map (lambda (r) (maps:get 'fail r)) reports))))
    (io:format "~n=============================~n")
    (io:format "GRAND TOTAL: total=~p pass=~p fail=~p~n" (list total pass fail))
    (io:format "=============================~n")
    (map 'reports reports 'total total 'pass pass 'fail fail)))

;; --------------------------------------------------------------------
;; per-vector check
;; --------------------------------------------------------------------

(defun check-vector (vec)
  (let* ((id       (maps:get #"id" vec #"?"))
         (input    (maps:get #"input" vec #""))
         (expected (maps:get #"expected" vec (map)))
         (exp-type (maps:get #"type" expected #"?"))
         (actual   (cbcl-parser:parse-message input)))
    (case (tuple exp-type actual)
      ;; Both success — compare structurally
      ((tuple #"success" (tuple 'ok parsed))
       (compare-success id input parsed (maps:get #"value" expected (map))))
      ;; Both error
      ((tuple #"error" (tuple 'error _reason))
       (map 'id id 'input input 'result 'pass))
      ;; Expected success but parser errored
      ((tuple #"success" (tuple 'error reason))
       (map 'id id 'input input 'result 'fail
            'why (iolist_to_binary
                   (io_lib:format "parser-error ~p; expected success"
                                  (list reason)))))
      ;; Expected error but parser succeeded
      ((tuple #"error" (tuple 'ok _parsed))
       (map 'id id 'input input 'result 'fail
            'why #"parser accepted; expected error"))
      ;; Anything else
      (other
       (map 'id id 'input input 'result 'fail
            'why (iolist_to_binary
                   (io_lib:format "unexpected shape: ~p"
                                  (list other))))))))

(defun compare-success (id input parsed expected)
  (let ((outcome (catch (collect-diffs parsed expected))))
    (cond
      ((=:= '() outcome)
       (map 'id id 'input input 'result 'pass))
      ((is_list outcome)
       (map 'id id 'input input 'result 'fail
            'why (iolist_to_binary
                   (string:join
                     (lists:map (lambda (d) (binary_to_list d)) outcome)
                     "; "))))
      ('true
       (map 'id id 'input input 'result 'fail
            'why (iolist_to_binary
                   (io_lib:format "diff-crash: ~p parsed=~p"
                                  (list outcome parsed))))))))

(defun collect-diffs (parsed expected)
  (let ((inner (maps:get 'message parsed parsed)))
    (lists:filter #'binary?/1
      (list
        (diff-message-type parsed (maps:get #"message_type" expected 'unspec))
        (diff-performative inner (maps:get #"performative" expected 'unspec))
        (diff-recipient    inner (maps:get #"recipient"    expected 'unspec))
        (diff-content      inner (maps:get #"content"      expected 'unspec))
        (diff-params       inner (maps:get #"parameters"   expected 'unspec))))))

(defun binary? (x) (is_binary x))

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
      ;; Expected "@bob"; parser strips the "@" to "bob".
      (case (binary:at expected 0)
        (#\@
         (let ((exp-no-at (binary:part expected 1
                                       (- (byte_size expected) 1))))
           (if (=:= exp-no-at actual-no-at)
             'skip
             (iolist_to_binary
               (io_lib:format "recipient: expected ~s got ~p"
                              (list expected actual-no-at))))))
        (_ 'skip)))))

(defun diff-content (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (let ((actual (maps:get 'content inner 'undefined)))
      (case actual
        ((tuple 'string s)
         (if (=:= s expected)
           'skip
           (iolist_to_binary
             (io_lib:format "content: expected ~p got string ~p"
                            (list expected s)))))
        (_ (iolist_to_binary
             (io_lib:format "content: expected ~p got ~p"
                            (list expected actual))))))))

(defun diff-params (inner expected)
  (if (=:= expected 'unspec)
    'skip
    (let* ((actual (maps:get 'params inner (map)))
           (expected-keys (lists:sort (maps:keys expected)))
           (actual-keys   (lists:sort (maps:keys actual))))
      (if (=:= expected-keys actual-keys)
        'skip
        (iolist_to_binary
          (io_lib:format "params keys: expected ~p got ~p"
                         (list expected-keys actual-keys)))))))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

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
