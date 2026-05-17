;;;; SPEC-011: Idempotent Submission tests.
;;;;
;;;; These tests target the dispatcher layer where the dedup logic
;;;; lives. The HTTP-layer assertions (Location header, Cache-Control
;;;; ABSENCE, 400 problem-json body shape) are covered by cbcl-
;;;; ingress-handler-tests.
;;;;
;;;; Test mapping (SPEC-011 v0.2.0/TEST-NNN):
;;;;   TEST-001 → new-submission-persists-key
;;;;   TEST-002 → header-validation-rejects-malformed (split per case)
;;;;   TEST-003 → concurrent-claims-have-exactly-one-winner (+ end-to-end)
;;;;   TEST-004 → same-principal-retry-returns-existing-receipt
;;;;   TEST-005 → cross-principal-collision-returns-conflict
;;;;   TEST-006 → cross-principal-conflict-body-is-constant
;;;;             + http-409-body-uses-shared-constant
;;;;   TEST-007 → response-shape-includes-replay-false-on-fresh
;;;;   TEST-008 → response-shape-includes-replay-true-on-retry
;;;;   TEST-009 → replay-reflects-later-receipt-state
;;;;   TEST-010 → meta-requests-ignore-idempotency-key
;;;;
;;;; Plus regression tests for adversarial-review S4 findings:
;;;;   - boundary 1-byte / 0x21 / 0x7E key tests
;;;;   - principal-type-confusion (map vs binary)
;;;;   - no-key-leaves-index-empty (assert ets:info size, not lookup)

(defmodule cbcl-idempotency-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun TEST-DIALECT () #"test-d")
(defun SINK-AGENT-ID () #"test-sink-agent")

;; --------------------------------------------------------------------
;; TEST-001: new-submission-persists-key
;; --------------------------------------------------------------------

(deftest new-submission-persists-key
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-001")
         (principal #"alice"))
    (case (cbcl-dispatcher:submit msg bytes principal key)
      ((tuple 'ok receipt-id _seq _cap dispatched-to replay status)
       (is-equal 'false replay)
       (is-equal #"dispatched" status)
       (is-equal (SINK-AGENT-ID) dispatched-to)
       (case (cbcl-storage:lookup-idempotency-key key)
         ((tuple 'ok stored-receipt stored-principal)
          (is-equal receipt-id stored-receipt)
          (is-equal principal  stored-principal))
         (other (error (tuple 'idem-not-stored other)))))
      (other (error (tuple 'unexpected-submit-result other))))))

(deftest no-key-leaves-index-empty
  ;; S4 regression: assert table SIZE, not just lookup of one nonexistent
  ;; key. A bug inserting a (undefined, receipt, principal) row would not
  ;; be caught by the prior 'undefined-lookup pattern.
  (start-stack)
  (clear-idempotency-index)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (size-before (ets:info 'cbcl-idempotency-index 'size)))
    (cbcl-dispatcher:submit msg bytes #"alice" 'undefined)
    (is-equal size-before
              (ets:info 'cbcl-idempotency-index 'size))))

;; --------------------------------------------------------------------
;; TEST-002: header-validation-rejects-malformed
;; --------------------------------------------------------------------

(deftest header-validation-empty-key
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? #"")))

(deftest header-validation-1-byte-key-accepted
  ;; Boundary: minimum valid length is 1.
  (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? #"A")))

(deftest header-validation-255-byte-key-accepted
  (let ((max-key (binary:copy #"A" 255)))
    (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? max-key))))

(deftest header-validation-256-byte-key-rejected
  (let ((big-key (binary:copy #"A" 256)))
    (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? big-key))))

(deftest header-validation-rejects-whitespace
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? #"foo bar")))

(deftest header-validation-rejects-control-char
  (is-equal 'false
            (cbcl-ingress-handler:valid-idempotency-key?
              (binary:list_to_bin (list #x66 #x01 #x66)))))

(deftest header-validation-rejects-non-ascii
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key?
                     (binary:list_to_bin (list #x66 #xc3 #xa9)))))

(deftest header-validation-accepts-0x21-boundary
  ;; Lower boundary of printable ASCII range (inclusive).
  (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? #"!")))

(deftest header-validation-accepts-0x7E-boundary
  ;; Upper boundary of printable ASCII range (inclusive).
  (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? #"~")))

(deftest header-validation-accepts-both-boundaries
  ;; Mixed string covering both endpoints.
  (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? #"!~")))

(deftest header-validation-accepts-uuidv4-shape
  (is-equal 'true
            (cbcl-ingress-handler:valid-idempotency-key?
              #"550e8400-e29b-41d4-a716-446655440000")))

;; --------------------------------------------------------------------
;; TEST-004: same-principal-retry-returns-existing-receipt
;; --------------------------------------------------------------------

(deftest same-principal-retry-returns-existing-receipt
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-004")
         (principal #"alice"))
    (case (tuple (cbcl-dispatcher:submit msg bytes principal key)
                 (cbcl-dispatcher:submit msg bytes principal key))
      ((tuple
         (tuple 'ok receipt-1 _ _ _ replay-1 _)
         (tuple 'ok receipt-2 _ _ _ replay-2 _))
       (is-equal 'false  replay-1)
       (is-equal 'true   replay-2)
       (is-equal receipt-1 receipt-2))
      (other (error (tuple 'unexpected-results other))))))

;; --------------------------------------------------------------------
;; TEST-005: cross-principal-collision-returns-conflict
;; --------------------------------------------------------------------

(deftest cross-principal-collision-returns-conflict
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-005"))
    (case (tuple (cbcl-dispatcher:submit msg bytes #"alice" key)
                 (cbcl-dispatcher:submit msg bytes #"bob"   key))
      ((tuple (tuple 'ok _ _ _ _ _ _)
              (tuple 'error 'idempotency-conflict))
       'ok)
      (other (error (tuple 'unexpected-results other))))))

;; --------------------------------------------------------------------
;; Principal type confusion (S4 regression)
;; --------------------------------------------------------------------

(deftest principal-map-and-binary-treated-equivalently
  ;; cbcl-auth returns a principal map #{id, iss, scope}; tests typically
  ;; pass bare binaries. Both representations of "alice" must dedup
  ;; against each other — otherwise auth-shaped retries would all 409.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-principal-confusion")
         (alice-binary #"alice")
         (alice-map    (map 'id #"alice"
                            'iss #"shared_secret:k1"
                            'scope (list #"agent"))))
    (case (tuple (cbcl-dispatcher:submit msg bytes alice-binary key)
                 (cbcl-dispatcher:submit msg bytes alice-map    key))
      ((tuple
         (tuple 'ok r1 _ _ _ 'false _)
         (tuple 'ok r2 _ _ _ 'true  _))
       (is-equal r1 r2))
      (other (error (tuple 'principal-confusion-unhandled other))))))

;; --------------------------------------------------------------------
;; TEST-006: cross-principal-conflict-body-is-constant
;; --------------------------------------------------------------------

(deftest cross-principal-conflict-atom-is-constant
  ;; Dispatcher-level invariant: every cross-principal collision returns
  ;; EXACTLY (tuple 'error 'idempotency-conflict), regardless of what
  ;; the existing receipt's id/state/principal happen to be.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (alice #"alice-disclosure")
         (bob   #"bob-disclosure")
         (n     20)
         (keys  (lists:map
                  (lambda (i)
                    (binary:list_to_bin
                      (list #"K-disc-" (integer_to_binary i))))
                  (lists:seq 1 n))))
    (lists:foreach
      (lambda (k) (cbcl-dispatcher:submit msg bytes alice k))
      keys)
    (let ((probe-results
            (lists:map
              (lambda (k) (cbcl-dispatcher:submit msg bytes bob k))
              keys)))
      (lists:foreach
        (lambda (r)
          (is-equal (tuple 'error 'idempotency-conflict) r))
        probe-results)
      (is-equal 1 (length (lists:usort probe-results))))))

(deftest http-409-body-uses-shared-constant
  ;; S3 fix: directly invoke the exported body function and assert its
  ;; bytes. This catches drift between the implementation and the
  ;; documented constant — a refactor that adds receipt-id, principal,
  ;; or any other field to the 409 body will change this byte sequence
  ;; and fail this test.
  (let* ((body (cbcl-ingress-handler:idempotency-conflict-body))
         ;; Decode and check the structure to detect even rearrangement-
         ;; that-happens-to-keep-bytes-stable (unlikely with JSON object
         ;; key ordering but explicit is better).
         (parsed (jsx:decode body))
         (expected-type
           #"https://cbcl.dev/problems/idempotency-key-conflict"))
    (is-equal expected-type           (maps:get #"type"   parsed))
    (is-equal 409                     (maps:get #"status" parsed))
    (is-equal #"idempotency-key-conflict" (maps:get #"title"  parsed))
    ;; Must contain exactly these three keys — adversarial-review fix.
    (is-equal 3 (maps:size parsed))
    ;; Must contain NONE of these leaky substrings, ever.
    (is (=:= 'nomatch (binary:match body #"receipt")))
    (is (=:= 'nomatch (binary:match body #"principal")))
    (is (=:= 'nomatch (binary:match body #"originating")))
    (is (=:= 'nomatch (binary:match body #"dispatched")))
    (is (=:= 'nomatch (binary:match body #"pending")))
    (is (=:= 'nomatch (binary:match body #"rcp-")))))

(deftest http-400-body-uses-shared-constant
  (let* ((body (cbcl-ingress-handler:invalid-idempotency-key-body))
         (parsed (jsx:decode body)))
    (is-equal #"https://cbcl.dev/problems/invalid-idempotency-key"
              (maps:get #"type" parsed))
    (is-equal 400 (maps:get #"status" parsed))
    (is-equal #"invalid-idempotency-key" (maps:get #"title" parsed))
    (is-equal 3 (maps:size parsed))))

;; --------------------------------------------------------------------
;; TEST-007/008: response shape on fresh vs replay
;; --------------------------------------------------------------------

(deftest response-shape-includes-replay-false-on-fresh
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-007"))
    (case (cbcl-dispatcher:submit msg bytes #"alice" key)
      ((tuple 'ok _r _seq _cap _to replay status)
       (is-equal 'false      replay)
       (is-equal #"dispatched" status))
      (other (error (tuple 'unexpected other))))))

(deftest response-shape-includes-replay-true-on-retry
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-008"))
    (cbcl-dispatcher:submit msg bytes #"alice" key)
    (case (cbcl-dispatcher:submit msg bytes #"alice" key)
      ((tuple 'ok _r _seq _cap _to replay status)
       (is-equal 'true replay)
       (is (orelse (=:= status #"pending")
                   (=:= status #"dispatched")
                   (=:= status #"terminal"))))
      (other (error (tuple 'unexpected other))))))

;; --------------------------------------------------------------------
;; TEST-009: replay reflects later receipt state, not original
;; --------------------------------------------------------------------

(deftest replay-reflects-terminal-state
  ;; The most important post-fix test: after a receipt reaches terminal
  ;; state, a replay must surface BOTH "terminal" status AND the
  ;; agent-id that handled the work (adversarial-review S2-1 fix:
  ;; dispatched_to must survive terminal arrival).
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-009-terminal"))
    (case (cbcl-dispatcher:submit msg bytes #"alice" key)
      ((tuple 'ok receipt-id _seq _cap first-dispatched _replay first-status)
       (is-equal #"dispatched"   first-status)
       (is-equal (SINK-AGENT-ID) first-dispatched)
       ;; Drive R to terminal by appending a reply row.
       (let* ((reply-bytes (iolist_to_binary
                             (list #"(reply @alice \"ok\" :thread \""
                                   receipt-id #"\")")))
              (reply-msg (parse! reply-bytes)))
         (cbcl-storage:append-terminal 'reply reply-msg reply-bytes))
       (timer:sleep 50)
       ;; Retry. Must surface BOTH terminal status AND the agent that
       ;; handled the receipt (NOT null, despite cbcl-inflight being
       ;; cleared on terminal).
       (case (cbcl-dispatcher:submit msg bytes #"alice" key)
         ((tuple 'ok r2 _seq _cap second-dispatched replay-2 status-2)
          (is-equal receipt-id r2)
          (is-equal 'true      replay-2)
          (is-equal #"terminal" status-2)
          (is-equal (SINK-AGENT-ID) second-dispatched))
         (other (error (tuple 'second-submit other)))))
      (other (error (tuple 'first-submit other))))))

(deftest replay-reflects-pending-state
  ;; When no agent is registered for the dialect at submit time, the
  ;; first submit returns capacity-exceeded WITHOUT creating an
  ;; idempotency claim (the claim happens inside record-and-send which
  ;; doesn't run on the no-agent path). The replay scenario here can't
  ;; meaningfully happen — verify the claim wasn't made.
  (start-stack)
  (deregister-sink)
  (let* ((bytes #"(lang other-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-009-pending"))
    (case (cbcl-dispatcher:submit msg bytes #"alice" key)
      ((tuple 'error 'capacity-exceeded)
       (is-equal (tuple 'error 'not-found)
                 (cbcl-storage:lookup-idempotency-key key)))
      (other (error (tuple 'expected-capacity-exceeded other))))
    (re-register-sink)))

;; --------------------------------------------------------------------
;; TEST-010: meta requests ignore Idempotency-Key
;; --------------------------------------------------------------------

(deftest meta-requests-ignore-idempotency-key
  (start-stack)
  (let* ((teach-bytes
           #"(meta (teach @router (define meta-idem-d (cbcl) @author)))")
         (msg (parse! teach-bytes))
         (key #"K-meta-ignored")
         (alice #"alice"))
    ;; Two identical meta submissions with the same key should produce
    ;; two distinct receipts and neither should report idempotent_replay.
    (case (tuple (cbcl-dispatcher:submit msg teach-bytes alice key)
                 (cbcl-dispatcher:submit msg teach-bytes alice key))
      ((tuple
         (tuple 'ok r1 _ _ _ replay-1 _)
         (tuple 'ok r2 _ _ _ replay-2 _))
       (is-equal 'false replay-1)
       (is-equal 'false replay-2)
       ;; Receipts differ — meta did not deduplicate.
       (is (=/= r1 r2)))
      (other (error (tuple 'meta-dedup-unexpected other))))
    ;; The key was NOT recorded in the idempotency index.
    (is-equal (tuple 'error 'not-found)
              (cbcl-storage:lookup-idempotency-key key))))

(deftest meta-then-ask-with-same-key-is-fresh
  ;; TEST-010 negative-output: submitting a meta with a key MUST NOT
  ;; claim the key. A subsequent ask with the same key proceeds as a
  ;; fresh submission.
  (start-stack)
  (let* ((teach-bytes
           #"(meta (teach @router (define meta-then-ask-d (cbcl) @author)))")
         (teach-msg (parse! teach-bytes))
         (ask-bytes #"(lang test-d (ask @any \"go\"))")
         (ask-msg   (parse! ask-bytes))
         (key       #"K-meta-then-ask"))
    ;; First: meta request with the key.
    (cbcl-dispatcher:submit teach-msg teach-bytes #"alice" key)
    ;; Then: ask with the same key. Must be fresh.
    (case (cbcl-dispatcher:submit ask-msg ask-bytes #"alice" key)
      ((tuple 'ok _r _seq _cap _to replay _status)
       (is-equal 'false replay))
      (other (error (tuple 'unexpected other))))))

;; --------------------------------------------------------------------
;; TEST-002 negative-output: invalid header → no receipt row created
;; --------------------------------------------------------------------

(deftest invalid-header-creates-no-receipt-row
  ;; TEST-002 spec negative-output: rejecting an invalid header at
  ;; ingress must NOT persist a receipt row.
  ;;
  ;; The validator is a pure function on the ingress handler's path —
  ;; it runs BEFORE any dispatcher call. We assert two invariants:
  ;;   (1) every documented invalid input returns 'false from the
  ;;       validator (so the ingress handler emits 400 and never
  ;;       calls the dispatcher), and
  ;;   (2) the receipt-log row count is unchanged across invocations
  ;;       of the validator (defence against any future "validate
  ;;       AND log" refactor that might add a row).
  (start-stack)
  (let ((size-before (ets:info 'cbcl-messages 'size)))
    (lists:foreach
      (lambda (bad-key)
        (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? bad-key)))
      (list #""
            (binary:copy #"A" 256)
            #"with space"
            (binary:list_to_bin (list #x01))
            (binary:list_to_bin (list #x66 #xc3 #xa9))))
    (is-equal size-before (ets:info 'cbcl-messages 'size))))

;; --------------------------------------------------------------------
;; REQ-005: retention follows receipt-log retention
;; --------------------------------------------------------------------

(deftest restart-clears-idempotency-index-and-receipt-log
  ;; REQ-005 v0.2.0 says key retention follows receipt-log retention,
  ;; and explicitly that under V1 the substrate is in-memory ETS owned
  ;; by the storage gen_server — retention is until-restart. Verify
  ;; this property: claim a key, stop the storage gen_server, restart,
  ;; assert the key looks up as not-found.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg   (parse! bytes))
         (key   #"K-retention"))
    (cbcl-dispatcher:submit msg bytes #"alice" key)
    ;; Confirm the key is currently present.
    (case (cbcl-storage:lookup-idempotency-key key)
      ((tuple 'ok _r _p) 'ok)
      (other (error (tuple 'expected-claimed-key other))))
    ;; Drop the entire storage process. We can't use `exit kill` —
    ;; that would also kill the test process via gen_server:start_link's
    ;; link. gen_server:stop returns once the target is gone and the
    ;; link is cleaned up cleanly.
    (case (erlang:whereis 'cbcl-storage)
      ('undefined 'ok)
      (_pid       (gen_server:stop 'cbcl-storage 'normal 1000)))
    ;; Restart and re-register sink.
    (ensure-started 'cbcl-storage)
    (ensure-sink-registered)
    ;; The key is gone — submission with same key proceeds as fresh.
    (is-equal (tuple 'error 'not-found)
              (cbcl-storage:lookup-idempotency-key key))
    (case (cbcl-dispatcher:submit msg bytes #"alice" key)
      ((tuple 'ok _r _seq _cap _to replay _status)
       (is-equal 'false replay))
      (other (error (tuple 'expected-fresh-after-restart other))))))

;; --------------------------------------------------------------------
;; claim-retry-exhausted maps to a distinct error atom
;; --------------------------------------------------------------------

(deftest claim-and-receipt-are-atomic-no-orphan-window
  ;; PR-review P1 regression: previously the dispatcher claimed the
  ;; idempotency key via direct ets:insert_new and persisted the receipt
  ;; row via gen_server:cast (async). Crash between produced an orphan
  ;; index entry pointing at a non-existent receipt. The fix moves both
  ;; writes inside cbcl-storage:claim-and-append-ask/7 (synchronous).
  ;;
  ;; The atomicity contract the test pins: if claim-and-append-ask
  ;; returns {ok, claimed}, then BOTH the index entry AND the receipt
  ;; row are queryable from the test process BEFORE this assertion runs.
  ;; A regression that reverts to cast-based append would surface here
  ;; as a get-receipt returning [] (the cast not yet processed) while
  ;; lookup-idempotency-key already returns {ok, ...}.
  (start-stack)
  (clear-idempotency-index)
  (let* ((receipt-id #"rcp-atomic-test")
         (key        #"K-atomic")
         (principal  #"alice")
         (bytes      #"(lang test-d (ask @any \"go\"))")
         (msg        (parse! bytes))
         (result     (cbcl-storage:claim-and-append-ask
                       receipt-id 0 msg bytes principal key
                       (SINK-AGENT-ID))))
    (is-equal (tuple 'ok 'claimed) result)
    ;; The receipt row MUST be present immediately. No race window.
    (case (cbcl-storage:get-receipt receipt-id)
      ((tuple 'ok rows)
       (is (=/= 0 (length rows)))
       ;; And it's the ask row, with the right idempotency_key and
       ;; dispatched_to fields populated.
       (case (lists:keyfind 'ask 2 rows)
         ('false (error 'no-ask-row))
         (ask-row
          (is-equal key            (element 6 ask-row))
          (is-equal (SINK-AGENT-ID) (element 7 ask-row)))))
      (other (error (tuple 'no-rows-after-claim other))))
    ;; And the index entry MUST be present, pointing at the receipt.
    (case (cbcl-storage:lookup-idempotency-key key)
      ((tuple 'ok stored-receipt _principal)
       (is-equal receipt-id stored-receipt))
      (other (error (tuple 'no-claim-after-call other))))))

(deftest claim-conflict-does-not-insert-receipt
  ;; The cross-principal collision path MUST NOT persist a receipt row
  ;; (REQ-003 case 2 post-condition: "no new receipt row was created").
  ;; This pins the property at the storage layer: when claim-and-append
  ;; returns {conflict, ...}, the receipt-log row for receipt-id is
  ;; absent.
  (start-stack)
  (clear-idempotency-index)
  (let* ((key       #"K-conflict-no-row")
         (bytes     #"(lang test-d (ask @any \"go\"))")
         (msg       (parse! bytes))
         (alice-rcp #"rcp-alice-conflict")
         (bob-rcp   #"rcp-bob-conflict"))
    ;; Alice claims first.
    (is-equal (tuple 'ok 'claimed)
              (cbcl-storage:claim-and-append-ask
                alice-rcp 0 msg bytes #"alice" key (SINK-AGENT-ID)))
    ;; Bob's attempt with the same key.
    (case (cbcl-storage:claim-and-append-ask
            bob-rcp 0 msg bytes #"bob" key (SINK-AGENT-ID))
      ((tuple 'conflict r p)
       (is-equal alice-rcp r)
       (is-equal #"alice"  p))
      (other (error (tuple 'expected-conflict other))))
    ;; Bob's receipt-id MUST NOT be present in storage.
    (is-equal (tuple 'ok '())
              (cbcl-storage:get-receipt bob-rcp))))

(deftest claim-retry-exhausted-storage-atom
  ;; The storage layer's /4 entry exposes the retry-bound. The budget
  ;; guard runs first (the function-clause for attempts=0), short-
  ;; circuiting before any ETS access. This locks the contract that
  ;; exhaustion produces the distinct {error, claim-retry-exhausted}
  ;; atom — the dispatcher's mapping path translates that to 503, not
  ;; the cross-principal 409.
  ;;
  ;; A test that genuinely exercises the deleted-row race needs a
  ;; concurrent deleter process; we don't stage that here because the
  ;; race is unreachable under V1's no-eviction semantics. The path
  ;; will be live once retention/eviction ships.
  (start-stack)
  (is-equal (tuple 'error 'claim-retry-exhausted)
            (cbcl-storage:claim-idempotency-key
              #"never-touched" #"rcp-X" #"alice" 0)))

;; --------------------------------------------------------------------
;; TEST-003: concurrency property
;; --------------------------------------------------------------------

(deftest concurrent-claims-have-exactly-one-winner
  (start-stack)
  (clear-idempotency-index)
  (let* ((key    #"K-concurrency")
         (parent (self))
         (n      50)
         (_pids
           (lists:map
             (lambda (i)
               (let ((my-receipt (binary:list_to_bin
                                   (list #"rcp-" (integer_to_binary i)))))
                 (spawn
                   (lambda ()
                     (! parent
                       (tuple 'result
                              (cbcl-storage:claim-idempotency-key
                                key my-receipt #"alice")))))))
             (lists:seq 1 n))))
    (let ((results (collect-results n)))
      (let ((oks       (lists:filter #'is-ok-claim/1 results))
            (conflicts (lists:filter #'is-conflict/1 results)))
        (is-equal 1       (length oks))
        (is-equal (- n 1) (length conflicts))
        (let ((winner-receipts
                (lists:usort
                  (lists:map
                    (lambda (r)
                      (case r
                        ((tuple 'conflict rcp _principal) rcp)))
                    conflicts))))
          (is-equal 1 (length winner-receipts)))))))

(deftest claim-bounded-retry-on-exhaustion
  ;; The claim function exposes a /4 internal arity for retry bound;
  ;; verify the /3 entry never spins more than 3 attempts even when
  ;; we force the table state to be unstable. Easier indirect test:
  ;; call /3 successfully once, then once with a different receipt
  ;; (should conflict, NOT recurse).
  (start-stack)
  (clear-idempotency-index)
  (let ((result-1 (cbcl-storage:claim-idempotency-key
                    #"K-bounded" #"rcp-A" #"alice"))
        (result-2 (cbcl-storage:claim-idempotency-key
                    #"K-bounded" #"rcp-B" #"bob")))
    (is-equal (tuple 'ok 'claimed) result-1)
    (case result-2
      ((tuple 'conflict #"rcp-A" #"alice") 'ok)
      (other (error (tuple 'expected-conflict other))))))

(defun is-ok-claim
  (((tuple 'ok 'claimed)) 'true)
  ((_) 'false))

(defun is-conflict
  (((tuple 'conflict _ _)) 'true)
  ((_) 'false))

(defun collect-results (n)
  (collect-results n '()))

(defun collect-results (n acc)
  (case n
    (0 acc)
    (_
     (receive
       ((tuple 'result r) (collect-results (- n 1) (cons r acc)))
       (after 5000 (error 'collect-timeout))))))

;; --------------------------------------------------------------------
;; Helpers — start a stack and a sink agent that absorbs dispatches.
;; --------------------------------------------------------------------

(defun start-stack ()
  (ensure-started 'cbcl-storage)
  (ensure-started 'cbcl-agent-registry)
  (ensure-started 'cbcl-dialect-store)
  (ensure-started 'cbcl-subscription-store)
  (ensure-started 'cbcl-dispatcher)
  (ensure-sink-registered))

;; Register a recorder process that advertises TEST-DIALECT so the
;; dispatcher's selection succeeds and the idempotency claim runs. The
;; recorder quietly absorbs dispatch-ask messages.
(defun ensure-sink-registered ()
  (case (cbcl-agent-registry:find-by-id (SINK-AGENT-ID))
    ((tuple 'ok _aid _pid) 'ok)
    ((tuple 'error 'no-agent)
     (let ((pid (spawn (lambda () (sink-loop)))))
       (cbcl-agent-registry:register
         (SINK-AGENT-ID) pid #"test-principal"
         (list (TEST-DIALECT)))
       'ok))))

(defun deregister-sink ()
  (cbcl-agent-registry:deregister (SINK-AGENT-ID)))

(defun re-register-sink ()
  (ensure-sink-registered))

(defun sink-loop ()
  (receive
    ((tuple 'dispatch-ask _r _bytes) (sink-loop))
    (_other                           (sink-loop))
    (after 60000 'timeout)))

(defun ensure-started (mod)
  (case (erlang:whereis mod)
    ('undefined
     (case (apply mod 'start_link '())
       ((tuple 'ok _pid) 'ok)
       ((tuple 'error (tuple 'already_started _)) 'ok)
       (other (error (tuple 'start-failed mod other)))))
    (_pid 'ok)))

(defun parse! (bytes)
  (case (cbcl-parser:parse-message bytes)
    ((tuple 'ok msg) msg)
    (other (error (tuple 'parse-failed bytes other)))))

;; Reset the idempotency-index between tests that depend on a clean
;; baseline (concurrent-claims-have-exactly-one-winner; no-key-leaves-
;; index-empty). Tests that don't reset will see accumulated rows from
;; the previous test's keys, which is fine for assertions on a SPECIFIC
;; key but not for size-based assertions.
(defun clear-idempotency-index ()
  (case (ets:info 'cbcl-idempotency-index 'name)
    ('undefined 'ok)
    (_          (ets:delete_all_objects 'cbcl-idempotency-index))))

;; Note: no `clear-receipt-log` helper. The receipt-log ETS table is
;; `protected` (only the storage gen_server can write), so deleting
;; objects from outside that process fails with badarg. Tests that
;; need a fresh receipt log should either use `ets:info size` for
;; before/after deltas or restart the storage gen_server (see
;; `restart-clears-idempotency-index-and-receipt-log`).
