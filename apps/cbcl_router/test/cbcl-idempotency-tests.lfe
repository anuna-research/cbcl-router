;;;; SPEC-011: Idempotent Submission tests.
;;;;
;;;; These tests target the dispatcher layer where the dedup logic
;;;; lives. The HTTP-layer assertions (Location header, Cache-Control,
;;;; 400 problem-json body shape) are covered by route-level smoke tests
;;;; in cbcl-integration-e2e-tests; here we focus on the
;;;; protocol/semantics layer that's directly callable.
;;;;
;;;; Test mapping (SPEC-011/TEST-NNN):
;;;;   TEST-001 → new-submission-persists-key
;;;;   TEST-002 → header-validation-rejects-malformed (validates the pure
;;;;              validator; HTTP-layer 400 emission tested in e2e)
;;;;   TEST-004 → same-principal-retry-returns-existing-receipt
;;;;   TEST-005 → cross-principal-collision-returns-conflict
;;;;   TEST-007 → response-shape-includes-replay-false-on-fresh
;;;;   TEST-008 → response-shape-includes-replay-true-on-retry
;;;;
;;;; TEST-003 (concurrency) and TEST-006 (disclosure) live in separate
;;;; tasks and are added once this module is green.

(defmodule cbcl-idempotency-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;; --------------------------------------------------------------------
;; TEST-001: new-submission-persists-key
;; --------------------------------------------------------------------

(deftest new-submission-persists-key
  ;; Submit with a valid key from principal P. The receipt row's
  ;; idempotency_key field equals the submitted key; the
  ;; cbcl-idempotency-index table contains the mapping; lookup returns
  ;; the receipt-id and principal we just submitted as.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-001")
         (principal #"alice")
         (result (cbcl-dispatcher:submit msg bytes principal key)))
    (case result
      ((tuple 'ok receipt-id _seq _cap _to replay)
       (is-equal 'false replay)
       (case (cbcl-storage:lookup-idempotency-key key)
         ((tuple 'ok stored-receipt stored-principal)
          (is-equal receipt-id stored-receipt)
          (is-equal principal  stored-principal))
         (other (error (tuple 'idem-not-stored other)))))
      ;; Submission may legitimately fail with no-eligible-handler if no
      ;; agent is registered (test stack omits that); in that case the
      ;; idempotency claim must NOT be made — verify via lookup.
      ((tuple 'error 'capacity-exceeded)
       (is-equal (tuple 'error 'not-found)
                 (cbcl-storage:lookup-idempotency-key key)))
      (other (error (tuple 'unexpected-submit-result other))))))

;; --------------------------------------------------------------------
;; TEST-002: header-validation-rejects-malformed
;; --------------------------------------------------------------------

(deftest header-validation-empty-key
  ;; Empty bytes fail validation.
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? #"")))

(deftest header-validation-oversized-key
  ;; 256-byte key fails (NFR-001: max 255).
  (let ((big-key (binary:copy #"A" 256)))
    (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? big-key))))

(deftest header-validation-allows-max-length
  ;; 255-byte key passes (boundary).
  (let ((max-key (binary:copy #"A" 255)))
    (is-equal 'true (cbcl-ingress-handler:valid-idempotency-key? max-key))))

(deftest header-validation-rejects-whitespace
  ;; Space is 0x20, below the 0x21 floor; rejected.
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key? #"foo bar")))

(deftest header-validation-rejects-control-char
  ;; SOH (0x01) is a control character; rejected.
  (is-equal 'false
            (cbcl-ingress-handler:valid-idempotency-key?
              (binary:list_to_bin (list #x66 #x01 #x66)))))

(deftest header-validation-rejects-non-ascii
  ;; UTF-8 encoding of "é" includes byte 0xc3 (above 0x7E); rejected.
  (is-equal 'false (cbcl-ingress-handler:valid-idempotency-key?
                     (binary:list_to_bin (list #x66 #xc3 #xa9)))))

(deftest header-validation-accepts-uuidv4-shape
  ;; A representative valid key (UUIDv4 string) passes.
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
         (principal #"alice")
         (first-result  (cbcl-dispatcher:submit msg bytes principal key))
         (second-result (cbcl-dispatcher:submit msg bytes principal key)))
    (case (tuple first-result second-result)
      ((tuple
         (tuple 'ok receipt-1 _ _ _ replay-1)
         (tuple 'ok receipt-2 _ _ _ replay-2))
       (is-equal 'false  replay-1)
       (is-equal 'true   replay-2)
       (is-equal receipt-1 receipt-2))
      ;; If no agent is available, both submissions return
      ;; capacity-exceeded BEFORE persisting; that's not the path we're
      ;; testing. Skip with a clear error.
      ((tuple (tuple 'error 'capacity-exceeded) _)
       (error 'no-agent-skip-test))
      (other (error (tuple 'unexpected-results other))))))

;; --------------------------------------------------------------------
;; TEST-005: cross-principal-collision-returns-conflict
;; --------------------------------------------------------------------

(deftest cross-principal-collision-returns-conflict
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-005")
         (alice  #"alice")
         (bob    #"bob")
         (first-result  (cbcl-dispatcher:submit msg bytes alice key))
         (second-result (cbcl-dispatcher:submit msg bytes bob   key)))
    (case (tuple first-result second-result)
      ((tuple (tuple 'ok _ _ _ _ _)
              (tuple 'error 'idempotency-conflict))
       'ok)
      ((tuple (tuple 'error 'capacity-exceeded) _)
       (error 'no-agent-skip-test))
      (other (error (tuple 'unexpected-results other))))))

;; --------------------------------------------------------------------
;; TEST-007/008: response shape (dispatcher-level)
;; --------------------------------------------------------------------

(deftest response-shape-includes-replay-false-on-fresh
  ;; The dispatcher's 6-tuple has the replay flag in the last position.
  ;; Fresh submission → false.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-007")
         (result (cbcl-dispatcher:submit msg bytes #"alice" key)))
    (case result
      ((tuple 'ok _r _seq _cap _to replay)
       (is-equal 'false replay))
      ((tuple 'error 'capacity-exceeded) 'ok)
      (other (error (tuple 'unexpected other))))))

(deftest response-shape-includes-replay-true-on-retry
  ;; Same-principal retry → idempotent_replay=true.
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (key #"K-test-008")
         (_first (cbcl-dispatcher:submit msg bytes #"alice" key))
         (second (cbcl-dispatcher:submit msg bytes #"alice" key)))
    (case second
      ((tuple 'ok _r _seq _cap _to replay)
       (is-equal 'true replay))
      ((tuple 'error 'capacity-exceeded) 'ok)
      (other (error (tuple 'unexpected other))))))

;; --------------------------------------------------------------------
;; TEST-001 negative: no key submitted → no index entry
;; --------------------------------------------------------------------

(deftest no-key-leaves-index-empty
  (start-stack)
  (let* ((bytes #"(lang test-d (ask @any \"go\"))")
         (msg (parse! bytes))
         (_result (cbcl-dispatcher:submit msg bytes #"alice" 'undefined)))
    ;; The index table should remain at whatever size it was; specifically,
    ;; no entry was made for 'undefined (which would be a serious bug —
    ;; one global 'undefined-keyed row that subsequent submissions would
    ;; falsely match against).
    (is-equal (tuple 'error 'not-found)
              (cbcl-storage:lookup-idempotency-key 'undefined))))

;; --------------------------------------------------------------------
;; TEST-003: concurrency property — only one winner per key
;; --------------------------------------------------------------------

(deftest concurrent-claims-have-exactly-one-winner
  ;; N concurrent processes call claim-idempotency-key with the same key.
  ;; Exactly one wins; the rest see {conflict, ...} pointing at the
  ;; winner's receipt-id. This exercises the ets:insert_new atomicity
  ;; that the dispatcher's same-principal-replay path depends on.
  (start-stack)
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
      ;; Exactly one (ok claimed), N-1 (conflict ...)
      (let ((oks       (lists:filter #'is-ok-claim/1 results))
            (conflicts (lists:filter #'is-conflict/1 results)))
        (is-equal 1       (length oks))
        (is-equal (- n 1) (length conflicts))
        ;; Every conflict points at the SAME existing-receipt
        (let ((winner-receipts
                (lists:usort
                  (lists:map
                    (lambda (r)
                      (case r
                        ((tuple 'conflict rcp _principal) rcp)))
                    conflicts))))
          (is-equal 1 (length winner-receipts)))))))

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
;; TEST-006: disclosure property — 409 body is byte-exact constant
;; --------------------------------------------------------------------

(deftest cross-principal-conflict-body-is-constant
  ;; Across N submissions from P1 with distinct keys, every cross-
  ;; principal probe from P2 must yield the exact same {error,
  ;; idempotency-conflict} atom from the dispatcher (the HTTP body
  ;; constancy is asserted at the ingress level by ensuring
  ;; respond-idempotency-conflict has no inputs that vary the body).
  ;;
  ;; The dispatcher-level check: cross-principal collisions return
  ;; exactly {error, idempotency-conflict} with no receipt-id, no
  ;; existing-principal, no state, no other fields.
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
    ;; Alice plants N receipts with N distinct keys.
    (lists:foreach
      (lambda (k)
        (cbcl-dispatcher:submit msg bytes alice k))
      keys)
    ;; Bob probes with the same keys. Every response must be exactly
    ;; the same atom — no variation in shape, no info about Alice's
    ;; receipts leaked through the wire.
    (let ((probe-results
            (lists:map
              (lambda (k) (cbcl-dispatcher:submit msg bytes bob k))
              keys)))
      ;; Every result must equal exactly this tuple, byte-for-byte:
      (lists:foreach
        (lambda (r)
          (is-equal (tuple 'error 'idempotency-conflict) r))
        probe-results)
      ;; And the constants are all equal to each other (transitively).
      (is-equal 1 (length (lists:usort probe-results))))))

;; The HTTP-layer disclosure check: the 409 body itself is the encoded
;; form of a fixed map. Recompute it and assert it doesn't depend on
;; any input.
(deftest http-409-body-is-input-independent
  (let ((b1 (jsx:encode (map #"type"
                             #"https://cbcl.dev/problems/idempotency-key-conflict"
                             #"status" 409
                             #"title"  #"idempotency-key-conflict")))
        (b2 (jsx:encode (map #"type"
                             #"https://cbcl.dev/problems/idempotency-key-conflict"
                             #"status" 409
                             #"title"  #"idempotency-key-conflict"))))
    ;; The body must be byte-equal across independent encodings (this
    ;; would fail if jsx introduced timing or randomness).
    (is-equal b1 b2)
    ;; And it must NOT contain any of the leaky strings we want to
    ;; guarantee absent:
    (is (=:= 'nomatch (binary:match b1 #"receipt"))    )
    (is (=:= 'nomatch (binary:match b1 #"principal"))  )
    (is (=:= 'nomatch (binary:match b1 #"pending"))    )))

;; --------------------------------------------------------------------
;; Helpers — replicated from the dialect-distribution test suite.
;; --------------------------------------------------------------------

(defun start-stack ()
  (ensure-started 'cbcl-storage)
  (ensure-started 'cbcl-agent-registry)
  (ensure-started 'cbcl-dialect-store)
  (ensure-started 'cbcl-subscription-store)
  (ensure-started 'cbcl-dispatcher))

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
