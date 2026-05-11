;;;; SPEC-009 end-to-end: a fresh agent discovers a dialect taught
;;;; to the router, learns it back via the meta query/teach grammar,
;;;; and registers itself as capable of that dialect — at which point
;;;; the dispatcher routes frames in that dialect to the agent.
;;;;
;;;; Wire protocol is cbcl-rs's canonical meta grammar:
;;;;   - producer  → (meta (teach @router (define <name> ...)))
;;;;   - consumer  → (meta (query (speak? <name>)))
;;;;     router    → (meta (teach @<consumer> (define <name> ...)))

(defmodule cbcl-dialect-distribution-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;; --------------------------------------------------------------------
;; tests
;; --------------------------------------------------------------------

(deftest end-to-end-teach-query-learn-advertise
  (start-stack)

  ;; Stage 1: producer teaches the router a dialect.
  (let* ((teach-bytes
           #"(meta (teach @router (define arena-v1 (cbcl) @producer-1)))")
         (teach-result (submit! teach-bytes #"producer-1"))
         (teach-receipt (ok-receipt teach-result))
         (teach-cap (ok-capability teach-result)))
    (is-equal #"meta:teach" teach-cap)
    (let* ((reply (parse-reply teach-receipt))
           (params (maps:get 'params reply))
           (digest (param-str params #"digest"))
           (name   (param-str params #"name")))
      (is-equal #"reply" (maps:get 'performative reply))
      (is-equal #"producer-1" (maps:get 'recipient reply))
      (is (is_binary digest))
      (is (> (byte_size digest) 0))
      (is-equal #"arena-v1" name)))

  ;; Stage 2: consumer queries — router replies with teach-back.
  (let* ((query-bytes  #"(meta (query (speak? arena-v1)))")
         (query-result (submit! query-bytes #"consumer-1"))
         (query-receipt (ok-receipt query-result))
         (teach-back   (parse-reply query-receipt)))
    (is-equal #"meta:query" (ok-capability query-result))
    (is-equal 'meta-message (maps:get 'kind teach-back))
    (is-equal #"teach"      (maps:get 'operation teach-back))
    (is-equal #"consumer-1" (maps:get 'recipient teach-back))
    (is-equal #"arena-v1"   (maps:get 'dialect_name teach-back)))

  ;; Stages 3+4: consumer self-advertises capability and receives a frame.
  (let* ((test-pid     (self))
         (consumer-pid (spawn (lambda () (consumer-loop test-pid)))))
    (cbcl-agent-registry:register
      #"consumer-1" consumer-pid #"consumer-1" (list #"arena-v1"))
    (let* ((arena-bytes
             #"(lang arena-v1 (ask @consumer-1 \"psi-commit\" :n 7))")
           (arena-result (submit! arena-bytes #"player-1")))
      (is-equal #"arena-v1:psi-commit" (ok-capability arena-result))
      (is-equal #"consumer-1"          (ok-dispatched-to arena-result))
      (receive
        ((tuple 'dispatch-received receipt-id)
         (is (is_binary receipt-id)))
        (after 1000 (error 'consumer-did-not-receive))))
    (exit consumer-pid 'normal)))

(deftest slice-2-subscriber-receives-push-on-teach
  (start-stack)
  ;; Stage A: a connected subscriber (fake WS pid) registers interest
  ;; in any `arena-*` dialect.
  (let* ((test-pid (self))
         (sub-pid  (spawn (lambda () (subscriber-loop test-pid)))))
    (cbcl-subscription-store:subscribe #"sub-1" sub-pid #"arena-*")

    ;; Stage B: producer teaches the router a matching dialect.
    (let* ((teach-bytes
             #"(meta (teach @router (define arena-pushed (cbcl) @producer-1)))")
           (result (submit! teach-bytes #"producer-1")))
      (is-equal #"meta:teach" (ok-capability result)))

    ;; Stage C: the subscriber gets a push-teach frame whose payload
    ;; is a meta-teach addressed to it carrying the new define.
    (receive
      ((tuple 'push-received frame)
       (let* ((parsed (parse! frame)))
         (is-equal 'meta-message    (maps:get 'kind parsed))
         (is-equal #"teach"         (maps:get 'operation parsed))
         (is-equal #"sub-1"         (maps:get 'recipient parsed))
         (is-equal #"arena-pushed"  (maps:get 'dialect_name parsed))))
      (after 1000 (error 'subscriber-did-not-receive-push)))
    (exit sub-pid 'normal)))

(deftest slice-2-non-matching-pattern-skipped
  (start-stack)
  (let* ((test-pid (self))
         (sub-pid  (spawn (lambda () (subscriber-loop test-pid)))))
    (cbcl-subscription-store:subscribe #"sub-narrow" sub-pid #"psi-*")
    (let* ((teach-bytes
             #"(meta (teach @router (define arena-other (cbcl) @producer-1)))")
           (_ (submit! teach-bytes #"producer-1")))
      (receive
        ((tuple 'push-received _frame)
         (error 'unexpected-push))
        (after 200 'ok)))
    (exit sub-pid 'normal)))

(deftest query-for-unknown-dialect-replies-error
  (start-stack)
  (let* ((query-bytes   #"(meta (query (speak? definitely-not-taught)))")
         (result        (submit! query-bytes #"consumer-x"))
         (receipt       (ok-receipt result))
         (reply         (parse-reply receipt))
         (params        (maps:get 'params reply))
         (reason        (param-str params #"reason")))
    (is-equal (tuple 'string #"error") (maps:get 'content reply))
    (is-equal #"router-does-not-speak" reason)))

;; --------------------------------------------------------------------
;; fixture + helpers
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

(defun submit! (bytes principal)
  (cbcl-dispatcher:submit (parse! bytes) bytes principal #"idem-test"))

(defun parse! (bytes)
  (case (cbcl-parser:parse-message bytes)
    ((tuple 'ok msg) msg)
    (other (error (tuple 'parse-failed bytes other)))))

(defun ok-receipt
  (((tuple 'ok r _ _ _)) r)
  ((other) (error (tuple 'submit-not-ok other))))

(defun ok-capability
  (((tuple 'ok _ _ c _)) c))

(defun ok-dispatched-to
  (((tuple 'ok _ _ _ d)) d))

(defun parse-reply (receipt-id)
  (case (cbcl-storage:get-receipt receipt-id)
    ((tuple 'ok rows)
     (let* ((sorted (lists:keysort 1 rows))
            (last-bytes (element 3 (lists:last sorted))))
       (parse! last-bytes)))))

(defun param-str (params key)
  (case (maps:get key params 'undefined)
    ((tuple 'string b) b)
    (_ 'undefined)))

(defun consumer-loop (test-pid)
  (receive
    ((tuple 'dispatch-ask receipt _bytes)
     (! test-pid (tuple 'dispatch-received receipt)))
    (_other
     (consumer-loop test-pid))
    (after 5000 'timeout)))

(defun subscriber-loop (test-pid)
  (receive
    ((tuple 'push-teach bytes)
     (! test-pid (tuple 'push-received bytes))
     (subscriber-loop test-pid))
    (_other
     (subscriber-loop test-pid))
    (after 5000 'timeout)))
