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
;; signed-member wire helpers (SPEC-012) — drive cbcl-agent-ws over the
;; signed wire: perform a signed hello (connect-PoP), then sign each frame.
;; --------------------------------------------------------------------

(defun ws-keypair ()
  (cbcl-crypto-ed25519:keygen (binary:copy (binary 99) 32)))

(defun ws-pubkey ()
  (let ((`#(,pk ,_sk) (ws-keypair))) pk))

;; Enrol an agent in the authorization registry (REQ-002) with the ws keypair's
;; public key and the given capability dialects. Starts the registry on demand.
(defun ws-enroll (agent-id caps)
  (ensure-started 'cbcl-auth-shell-registry)
  (cbcl-auth-shell-registry:register
    agent-id (ws-pubkey)
    ;; rotation => true so re-enrolment is idempotent across test runs (Mnesia
    ;; may persist between runs).
    (map 'capabilities caps 'status 'active 'enrolled_by #"test" 'rotation 'true)))

;; Perform a signed hello against a fresh handler state. Returns
;; #(ClientCtx HandlerState) with HandlerState authed and the agent registered.
;; ClientCtx = #{sk, hub, nonce, seq} for signing subsequent frames.
;; `dialects-src` is the literal dialect list, e.g. #"(sym-d)" or #"()".
(defun ws-connect (agent-id dialects-src)
  (let* ((`#(,pk ,sk) (ws-keypair))
         (hub    (cbcl-agent-ws:hub-id))
         (nonce  #"test-conn-nonce")
         (state0 (cbcl-agent-ws:initial-state hub nonce))
         (payload (iolist_to_binary
                    (list #"(hello @router :from @" agent-id
                          #" :key \"" (base64:encode pk)
                          #"\" :dialects " dialects-src #")")))
         (wire   (ws-frame sk hub nonce 1 #"router" payload))
         (`#(ok ,state1) (cbcl-agent-ws:websocket_handle (tuple 'binary wire) state0)))
    (tuple (map 'sk sk 'hub hub 'nonce nonce 'seq 1) state1)))

;; Sign the next frame for an established client ctx; audience is the payload's
;; own recipient (parser-resolved), matching the verifier. Returns #(Wire Ctx').
(defun ws-send (cctx payload)
  (let* ((seq       (+ 1 (maps:get 'seq cctx)))
         (recipient (cbcl-frame-recipient:extract payload))
         (wire      (ws-frame (maps:get 'sk cctx) (maps:get 'hub cctx)
                              (maps:get 'nonce cctx) seq recipient payload)))
    (tuple wire (maps:put 'seq seq cctx))))

(defun ws-frame (sk hub nonce seq audience payload)
  (let ((env (cbcl-signed-frame:envelope
               (cbcl-frame-verify:ds-tag) hub audience seq nonce payload)))
    (cbcl-signed-frame:encode seq payload (cbcl-crypto-ed25519:sign sk env))))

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

;; --------------------------------------------------------------------
;; regression: unsubscribe must only remove current WS pid
;; --------------------------------------------------------------------

(deftest stale-pid-unsubscribe-does-not-remove-reconnected-subscription
  (start-stack)
  (let* ((test-pid (self))
         (agent-id #"slice3-unsub-race")
         (pid-old  (spawn (lambda () (subscriber-loop test-pid))))
         (pid-new  (spawn (lambda () (subscriber-loop test-pid)))))
    (cbcl-subscription-store:subscribe agent-id pid-old #"old-*")
    (cbcl-subscription-store:subscribe agent-id pid-new #"new-*")

    ;; A stale connection for the same agent-id must not remove the
    ;; replacement subscription, which is tied to pid-new.
    (is-equal (tuple 'error 'stale-pid)
              (cbcl-subscription-store:unsubscribe agent-id pid-old))
    (case (ets:lookup 'cbcl-subscriptions agent-id)
      ((cons row _)
       (is-equal pid-new  (element 2 row))
       (is-equal #"new-*" (element 3 row)))
      (() (error 'subscription-illegally-removed)))

    ;; The current pid can still unsubscribe normally.
    (is-equal 'ok (cbcl-subscription-store:unsubscribe agent-id pid-new))
    (is-equal '() (ets:lookup 'cbcl-subscriptions agent-id))
    (exit pid-old 'normal)
    (exit pid-new 'normal)))

;; --------------------------------------------------------------------
;; regression: stale-pid terminal must not decr current session
;; --------------------------------------------------------------------

(deftest stale-pid-terminal-does-not-decr-reconnected-session
  ;; Agent A dispatches receipt R on pid-old. A disconnects and
  ;; reconnects under the same agent-id with pid-new — the registry
  ;; row is replaced with inflight=0 (the dead pid's work is no
  ;; longer ours). New work dispatched on pid-new brings the
  ;; counter to 1. A late terminal arriving from pid-old echoing R
  ;; matches agent-id but NOT the dispatched pid stored in the
  ;; in-flight row, so it must not decrement the new session.
  (start-stack)
  (let* ((test-pid  (self))
         (pid-old   (spawn (lambda () (recorder-loop test-pid 'old))))
         (pid-new   (spawn (lambda () (recorder-loop test-pid 'new)))))
    ;; Session 1
    (cbcl-agent-registry:register #"agent" pid-old #"p" (list #"d"))
    (let ((r1 (submit! #"(lang d (ask @any \"go\"))" #"prod")))
      (is-equal #"agent" (ok-dispatched-to r1))
      (is-equal 1 (cbcl-agent-registry:inflight-count #"agent"))
      (let ((receipt-id (ok-receipt r1)))
        ;; Reconnect under same id with new pid — counter resets to 0.
        (cbcl-agent-registry:register #"agent" pid-new #"p" (list #"d"))
        (is-equal 0 (cbcl-agent-registry:inflight-count #"agent"))
        ;; New work on the new session brings counter to 1.
        (submit! #"(lang d (ask @any \"go\"))" #"prod")
        (is-equal 1 (cbcl-agent-registry:inflight-count #"agent"))
        ;; Late terminal from pid-old echoing R1 — must be rejected.
        ;; echoes the matching fence (1) so it's the pid/session guard — not the
        ;; fence — that rejects this stale-session terminal.
        (let ((late (map 'kind 'simple-message
                         'performative #"reply"
                         'content (tuple 'string #"ok")
                         'params  (map #"thread" (tuple 'string receipt-id)
                                       #"fence"  (tuple 'integer 1)))))
          (cbcl-dispatcher:ack-terminal #"agent" pid-old late))
        (timer:sleep 50)
        (is-equal 1 (cbcl-agent-registry:inflight-count #"agent"))))
    (exit pid-old 'normal)
    (exit pid-new 'normal)))

;; --------------------------------------------------------------------
;; regression: WS meta replies addressed to agent-id, not principal
;; --------------------------------------------------------------------

(deftest ws-meta-reply-addressed-to-agent-id-not-principal
  ;; Principal id and agent-id can diverge (one credential, free
  ;; hello name). Inline meta replies over WS must use the hello
  ;; name so peers see frames addressed to a name they know.
  (start-stack)
  (submit! #"(meta (teach @router (define ws-addr (cbcl) @author)))"
           #"author")
  ;; Connect over the signed wire as "display-bot"; identity is the verified
  ;; hello handle (principal := agent-id), so the inline meta reply must be
  ;; addressed to that handle.
  (let* ((`#(,cctx ,state) (ws-connect #"display-bot" #"()"))
         (`#(,wire ,_)      (ws-send cctx #"(meta (query (speak? ws-addr)))"))
         (result            (cbcl-agent-ws:websocket_handle
                              (tuple 'binary wire) state)))
    (case result
      ((tuple frames _)
       (case frames
         ((cons (tuple 'binary bytes) _)
          (let ((reply (parse! bytes)))
            (is-equal #"teach"        (maps:get 'operation reply))
            (is-equal #"display-bot"  (maps:get 'recipient reply))))
         (_ (error 'no-binary-frame)))))))

;; --------------------------------------------------------------------
;; regression: clear-inflight-for must verify sender matches the
;; dispatched agent before touching the in-flight row
;; --------------------------------------------------------------------

(deftest terminal-from-wrong-agent-does-not-clear-inflight
  ;; Agent A is dispatched receipt R. Agent B (a separate session
  ;; that learned R somehow) sends a terminal echoing :thread R.
  ;; B's terminal must not delete A's in-flight row or decrement
  ;; A's counter — load accounting and thread affinity for A would
  ;; otherwise corrupt.
  (start-stack)
  (let* ((test-pid (self))
         (pid-a (spawn (lambda () (recorder-loop test-pid 'a))))
         (pid-b (spawn (lambda () (recorder-loop test-pid 'b)))))
    (cbcl-agent-registry:register #"alice" pid-a #"princ-a" (list #"dx"))
    (cbcl-agent-registry:register #"mallory" pid-b #"princ-m" (list #"dy"))
    (let* ((r1 (submit! #"(lang dx (ask @any \"go\"))" #"prod"))
           (receipt-id (ok-receipt r1)))
      (is-equal #"alice" (ok-dispatched-to r1))
      (is-equal 1 (cbcl-agent-registry:inflight-count #"alice"))
      ;; Mallory sends a reply echoing alice's receipt + the matching fence (1),
      ;; so it's the agent-id guard — not the fence — that rejects it.
      (let ((forged (map 'kind 'simple-message
                         'performative #"reply"
                         'content      (tuple 'string #"ok")
                         'params       (map #"thread" (tuple 'string receipt-id)
                                            #"fence"  (tuple 'integer 1)))))
        (cbcl-dispatcher:ack-terminal #"mallory" pid-b forged))
      ;; Give the cast a moment to process.
      (timer:sleep 50)
      ;; alice's counter must NOT have been decremented, and the
      ;; in-flight row must still exist so affinity still works.
      (is-equal 1 (cbcl-agent-registry:inflight-count #"alice"))
      (case (ets:lookup 'cbcl-inflight receipt-id)
        (() (error 'inflight-row-illegally-cleared))
        (_  'ok)))
    (exit pid-a 'normal)
    (exit pid-b 'normal)))

;; --------------------------------------------------------------------
;; regression: peer-teach lookup must be by agent-id, not dialect
;; --------------------------------------------------------------------

(deftest peer-teach-resolves-recipient-by-agent-id
  ;; (meta (teach @bob ...)) targets an agent identifier. Resolving
  ;; via select-agent/1 (which searches by dialect) would either:
  ;;   - miss agent bob if he doesn't happen to advertise a dialect
  ;;     literally named "bob", OR
  ;;   - hit a different agent that advertises a dialect named "bob".
  ;; Either is wrong. find-by-id/1 fixes both directions.
  (start-stack)
  (let* ((test-pid (self))
         (bob-pid  (spawn (lambda () (recorder-loop test-pid 'bob))))
         ;; carol advertises a dialect literally named "bob" — the
         ;; classic confused-deputy: she must not be selected as the
         ;; recipient of teach @bob.
         (carol-pid (spawn (lambda () (recorder-loop test-pid 'carol)))))
    (cbcl-agent-registry:register #"bob"   bob-pid   #"p1" (list #"chat"))
    (cbcl-agent-registry:register #"carol" carol-pid #"p2" (list #"bob"))
    ;; Peer-teach to @bob — should reach the not-implemented stub
    ;; (proving bob was resolved) rather than no-agent-for-recipient.
    (let* ((teach-bytes
             #"(meta (teach @bob (define peer-test (cbcl) @author)))")
           (result (submit! teach-bytes #"author")))
      (case result
        ((tuple 'error #"agent-teach-proxy-not-implemented") 'ok)
        (other (error (tuple 'unexpected-peer-teach-result other)))))
    (exit bob-pid   'normal)
    (exit carol-pid 'normal)))

;; --------------------------------------------------------------------
;; regressions: P1 bare-string render, P2 affinity dialect boundary,
;; P2 re-register preserves in-flight count
;; --------------------------------------------------------------------

(deftest bare-string-literal-in-define-renders-as-cbcl-string
  ;; cbcl-erl encodes Atom::Str inside dialect_def as a bare binary
  ;; (not {string, _}). Without a binary clause in the renderer, a
  ;; string literal like "hello" came out as <<"hello">> via
  ;; io_lib:format, corrupting the stored body so the teach-back
  ;; couldn't be re-parsed by consumers.
  (start-stack)
  (submit!
    #"(meta (teach @router (define str-lit (cbcl) @author \"hello-world\")))"
    #"author-1")
  ;; A query should teach-back a body that parses cleanly. If the
  ;; renderer corrupted it the parse fails on the stored bytes.
  (let* ((result (submit! #"(meta (query (speak? str-lit)))" #"asker"))
         (receipt (ok-receipt result))
         (teach-back (parse-reply receipt)))
    (is-equal #"teach"  (maps:get 'operation teach-back))
    (is-equal #"str-lit" (maps:get 'dialect_name teach-back))))

(deftest thread-affinity-does-not-cross-dialect-boundary
  ;; Agent A advertises dialect-x only. A submit in dialect-x lands
  ;; on A with receipt R. A follow-up frame in dialect-y carrying
  ;; :thread R must NOT route to A (A can't perform dialect-y). It
  ;; should fall through to normal selection — and with no agent
  ;; advertising dialect-y, return capacity-exceeded rather than
  ;; smuggling Y-work to an X-only handler.
  (start-stack)
  (let* ((test-pid (self))
         (pid-x (spawn (lambda () (recorder-loop test-pid 'x)))))
    (cbcl-agent-registry:register #"xy-x" pid-x #"princ-x" (list #"dialect-x"))
    (let* ((r1 (submit! #"(lang dialect-x (ask @any \"go\"))" #"producer"))
           (receipt-id (ok-receipt r1))
           (frame2 (iolist_to_binary
                     (list #"(lang dialect-y (ask @any \"jump\" :thread \""
                           receipt-id #"\"))")))
           (r2 (submit! frame2 #"producer")))
      (is-equal #"xy-x" (ok-dispatched-to r1))
      (case r2
        ((tuple 'error (tuple 'no-handler _)) 'ok)
        ((tuple 'ok _ _ _ dispatched)
         (error (tuple 'affinity-leaked-cross-dialect dispatched)))))
    (exit pid-x 'normal)))

(deftest re-register-preserves-inflight-count
  ;; SPEC-009 learn-and-re-advertise: an agent hellos again on the
  ;; same WS session to add a newly-learned dialect. Outstanding
  ;; in-flight asks must not be silently dropped — the counter has
  ;; to survive the re-insert so least-loaded selection treats the
  ;; agent honestly.
  (start-stack)
  (let* ((test-pid (self))
         (pid     (spawn (lambda () (recorder-loop test-pid 'r)))))
    (cbcl-agent-registry:register
      #"reg-a" pid #"princ" (list #"orig-d"))
    ;; Drive two dispatches to bump inflight to 2.
    (submit! #"(lang orig-d (ask @any \"work\"))" #"producer")
    (submit! #"(lang orig-d (ask @any \"work\"))" #"producer")
    (is-equal 2 (cbcl-agent-registry:inflight-count #"reg-a"))
    ;; Re-hello with an extra dialect from the same pid.
    (cbcl-agent-registry:register
      #"reg-a" pid #"princ" (list #"orig-d" #"learned-d"))
    (is-equal 2 (cbcl-agent-registry:inflight-count #"reg-a"))
    (exit pid 'normal)))

;; --------------------------------------------------------------------
;; SPEC-001 REQ-008: least-loaded dispatch + thread affinity
;; --------------------------------------------------------------------

(deftest dispatch-least-loaded-spreads-across-agents
  ;; Two idle agents advertising the same dialect: consecutive
  ;; submits should land on different agents (the second submit sees
  ;; agent-A at inflight=1, agent-B at 0 → routes to B).
  (start-stack)
  (let* ((test-pid (self))
         (pid-a (spawn (lambda () (recorder-loop test-pid 'a))))
         (pid-b (spawn (lambda () (recorder-loop test-pid 'b)))))
    (cbcl-agent-registry:register #"lb-a" pid-a #"princ-a" (list #"lb-dialect"))
    (cbcl-agent-registry:register #"lb-b" pid-b #"princ-b" (list #"lb-dialect"))
    (let* ((frame #"(lang lb-dialect (ask @any \"go\" :n 1))")
           (r1    (submit! frame #"producer-x"))
           (r2    (submit! frame #"producer-x")))
      (let ((who1 (ok-dispatched-to r1))
            (who2 (ok-dispatched-to r2)))
        (is-equal 'true (lists:member who1 (list #"lb-a" #"lb-b")))
        (is-equal 'true (lists:member who2 (list #"lb-a" #"lb-b")))
        (is (=/= who1 who2))))
    (exit pid-a 'normal)
    (exit pid-b 'normal)))

(deftest dispatch-thread-affinity-routes-to-original-handler
  ;; After dispatch lands receipt R on agent A, a follow-up submit
  ;; carrying :thread R must also go to A — even though A is the more
  ;; loaded agent (the affinity check beats least-loaded).
  (start-stack)
  (let* ((test-pid (self))
         (pid-a (spawn (lambda () (recorder-loop test-pid 'a))))
         (pid-b (spawn (lambda () (recorder-loop test-pid 'b)))))
    (cbcl-agent-registry:register #"aff-a" pid-a #"princ-a" (list #"aff-dialect"))
    (cbcl-agent-registry:register #"aff-b" pid-b #"princ-b" (list #"aff-dialect"))
    ;; Force agent-A to be the recipient of the first submit by giving
    ;; agent-B a head start in inflight. (Least-loaded picks A; A is now
    ;; busy at 1.)
    (cbcl-agent-registry:incr-inflight #"aff-b")
    (let* ((frame1 #"(lang aff-dialect (ask @any \"start\" :n 1))")
           (r1    (submit! frame1 #"producer-y"))
           (who1  (ok-dispatched-to r1))
           (receipt-id (ok-receipt r1)))
      (is-equal #"aff-a" who1)
      ;; Build a follow-up frame that explicitly threads R1. Without
      ;; affinity, least-loaded would pick B (inflight 1) over A
      ;; (inflight 2 after the first dispatch + the priming incr).
      (let* ((frame2 (iolist_to_binary
                       (list #"(lang aff-dialect (ask @any \"step\" :thread \""
                             receipt-id #"\"))")))
             (r2    (submit! frame2 #"producer-y"))
             (who2  (ok-dispatched-to r2)))
        (is-equal #"aff-a" who2)))
    (exit pid-a 'normal)
    (exit pid-b 'normal)))

;; --------------------------------------------------------------------
;; WS regression: forward-to-dispatcher returns reply bytes inline
;; --------------------------------------------------------------------

(deftest ws-meta-query-returns-reply-frame
  ;; A connected agent sending (meta (query (speak? X))) over /agent/v1
  ;; must receive the teach-back frame on its WebSocket, not a silent
  ;; ack. Drives cbcl-agent-ws's handler directly with a minimal state.
  (start-stack)
  ;; Plant a dialect so the query has something to teach back.
  (submit! #"(meta (teach @router (define ws-q-test (cbcl) @author)))"
           #"author-ws")
  (let* ((`#(,cctx ,state) (ws-connect #"asker" #"()"))
         (`#(,wire ,_)      (ws-send cctx #"(meta (query (speak? ws-q-test)))"))
         (result            (cbcl-agent-ws:websocket_handle
                              (tuple 'binary wire) state)))
    (case result
      ((tuple frames _new-state)
       (is (=/= 0 (length frames)))
       (case frames
         ((cons (tuple 'binary bytes) _)
          (let ((reply (parse! bytes)))
            (is-equal 'meta-message    (maps:get 'kind reply))
            (is-equal #"teach"         (maps:get 'operation reply))
            (is-equal #"asker"         (maps:get 'recipient reply))
            (is-equal #"ws-q-test"     (maps:get 'dialect_name reply))))
         (_ (error (tuple 'unexpected-frames frames))))))))

;; --------------------------------------------------------------------
;; regression: symbol dialects from hello must be routable
;; --------------------------------------------------------------------

(deftest symbol-dialect-from-hello-routes
  ;; cbcl-erl parses bare `(arena-v1)` as [{symbol, <<"arena-v1">>}]
  ;; rather than [<<"arena-v1">>]. The hello handler must unwrap that
  ;; to a binary so select-agent can match on the dialect name from
  ;; the incoming (lang arena-v1 …) frame. Drive the actual agent-ws
  ;; hello path end-to-end and then check the registry.
  (start-stack)
  ;; The signed hello carries `:dialects (sym-d)` as a bare symbol; the hello
  ;; field extractor must unwrap it to a routable binary so select-agent matches.
  ;; The agent must be enrolled for sym-d (REQ-002) to be granted the capability.
  (ws-enroll #"sym-agent" (list #"sym-d"))
  (ws-connect #"sym-agent" #"(sym-d)")
  (case (cbcl-agent-registry:select-agent #"sym-d")
    ((tuple 'ok aid _pid) (is-equal #"sym-agent" aid))
    (other                (error (tuple 'select-failed other)))))

;; --------------------------------------------------------------------
;; TEST-002: identity ≠ authorization — a signature-valid but UNauthorized
;; agent connects (identity verified) yet is refused the capability it
;; advertises and receives no routed asks for it (SPEC-012 REQ-002).
;; --------------------------------------------------------------------

(deftest unauthorized-identity-verified-but-refused-capability
  (start-stack)
  (ensure-started 'cbcl-auth-shell-registry)
  ;; "intruder" presents a valid signed hello but is NOT enrolled for secret-d.
  (let ((`#(,_cctx ,state) (ws-connect #"intruder" #"(secret-d)")))
    ;; identity is established — the signature verified, the connection authed
    (is-equal 'true (mref state 'authed))
    ;; but no capability is granted: the unauthorized dialect was dropped
    (is-equal '() (mref state 'dialects))
    ;; and the hub will not route secret-d asks to it
    (case (cbcl-agent-registry:select-agent #"secret-d")
      ((tuple 'ok aid _pid) (error (tuple 'unauthorized-got-capability aid)))
      (_                     'ok))))

;; --------------------------------------------------------------------
;; REQ-007: hard exactly-once under failover. A redispatch bumps the lease
;; fence; the previously-dispatched agent's late reply (stale fence) is
;; rejected, only the current-fence reply satisfies the receipt.
;; --------------------------------------------------------------------

(defun fence-terminal (receipt fence)
  (map 'kind         'simple-message
       'performative #"reply"
       'content      (tuple 'string #"ok")
       'params       (map #"thread" (tuple 'string receipt)
                          #"fence"  (tuple 'integer fence))))

(deftest exactly-once-stale-fence-reply-rejected
  (start-stack)
  (cbcl-agent-registry:register #"solo" (self) #"solo" (list #"fence-d"))
  (let* ((r       (submit! #"(lang fence-d (ask @any \"go\"))" #"prod"))
         (receipt (ok-receipt r)))
    (is-equal #"solo" (ok-dispatched-to r))
    (is-equal 1 (cbcl-agent-registry:inflight-count #"solo"))
    ;; redispatch on (simulated) silence bumps the fence to 2
    (let ((`#(ok ,_aid ,fence2) (cbcl-dispatcher:redispatch receipt)))
      (is-equal 2 fence2)
      ;; the original agent's late reply echoes the OLD fence (1) → rejected;
      ;; the receipt is still outstanding (inflight unchanged)
      (cbcl-dispatcher:ack-terminal #"solo" (self) (fence-terminal receipt 1))
      (timer:sleep 20)
      (is-equal 1 (cbcl-agent-registry:inflight-count #"solo"))
      ;; a reply bearing the CURRENT fence (2) satisfies the receipt
      (cbcl-dispatcher:ack-terminal #"solo" (self) (fence-terminal receipt 2))
      (timer:sleep 20)
      (is-equal 0 (cbcl-agent-registry:inflight-count #"solo")))))

;; TEST-004: a room-addressed ask reaches EXACTLY ONE capable agent (point-to-
;; point re-address), never both.
(defun relay-loop (test-pid id)
  (receive ((tuple 'dispatch-ask _r _b) (! test-pid (tuple 'got id)))))

(deftest exactly-one-agent-receives-routed-ask
  (start-stack)
  (let* ((test-pid (self))
         (a (spawn (lambda () (relay-loop test-pid 'a))))
         (b (spawn (lambda () (relay-loop test-pid 'b)))))
    (cbcl-agent-registry:register #"ra" a #"ra" (list #"one-d"))
    (cbcl-agent-registry:register #"rb" b #"rb" (list #"one-d"))
    (submit! #"(lang one-d (ask @any \"go\"))" #"prod")
    ;; exactly one relay reports; a second receive must time out
    (receive ((tuple 'got _who) 'ok) (after 500 (error 'none-received)))
    (receive ((tuple 'got who2) (error (tuple 'two-agents-received who2)))
             (after 200 'ok))
    (exit a 'normal)
    (exit b 'normal)))

;; TEST-007: an agent whose execution exceeds the lease keeps it via heartbeat
;; (no failover) — the sweep does not redispatch a freshly-heartbeated lease.
(deftest lease-heartbeat-prevents-redispatch
  (start-stack)
  (cbcl-agent-registry:register #"hb" (self) #"hb" (list #"hb-d"))
  (let ((receipt (ok-receipt (submit! #"(lang hb-d (ask @any \"go\"))" #"prod"))))
    ;; consume the initial dispatch for THIS receipt (ignore any cross-test strays)
    (receive ((tuple 'dispatch-ask r _b) (when (=:= r receipt)) 'ok)
             (after 500 (error 'no-dispatch)))
    (timer:sleep 30)
    ;; a heartbeat from a DIFFERENT agent must NOT refresh this lease
    (is-equal 'wrong-agent (cbcl-dispatcher:heartbeat receipt #"intruder" (self)))
    ;; the real holder's heartbeat refreshes the lease ts
    (is-equal 'ok (cbcl-dispatcher:heartbeat receipt #"hb" (self)))
    ;; sweep with ttl=20ms: idle-since-heartbeat (~0) < ttl → NOT redispatched
    (gen_server:call 'cbcl-dispatcher (tuple 'sweep-leases 20))
    (receive ((tuple 'dispatch-ask r2 _b2) (when (=:= r2 receipt))
              (error 'unexpected-redispatch))
             (after 200 'ok))
    (is-equal 1 (cbcl-agent-registry:inflight-count #"hb"))))

;; a silent lease (idle past ttl) is auto-redispatched by the sweep
(deftest lease-sweep-redispatches-silent-lease
  (start-stack)
  (cbcl-agent-registry:register #"q" (self) #"q" (list #"sweep-d"))
  (let ((r (submit! #"(lang sweep-d (ask @any \"go\"))" #"prod")))
    (is-equal #"q" (ok-dispatched-to r))
    (receive ((tuple 'dispatch-ask _ _) 'ok) (after 500 (error 'no-initial-dispatch)))
    ;; ttl=0 treats the lease as expired → redispatch
    (is (>= (gen_server:call 'cbcl-dispatcher (tuple 'sweep-leases 0)) 1))
    (receive ((tuple 'dispatch-ask _ _) 'ok) (after 500 (error 'no-redispatch)))))

;; CON-006: authorization is re-checked at dispatch — a grant REVOKED after the
;; agent connected+advertised must not receive routed asks.
(deftest dispatch-rechecks-authz-revoked-after-connect
  (start-stack)
  (ws-enroll #"revagent" (list #"rev-d"))
  (cbcl-agent-registry:register #"revagent" (self) #"revagent" (list #"rev-d"))
  ;; while enrolled+active, it routes
  (is-equal #"revagent" (ok-dispatched-to
                          (submit! #"(lang rev-d (ask @any \"go\"))" #"prod")))
  ;; revoke the grant — the routing registry still lists it, but dispatch must
  ;; re-check authz and refuse to route
  (cbcl-auth-shell-registry:revoke #"revagent")
  (case (submit! #"(lang rev-d (ask @any \"go2\"))" #"prod")
    ((tuple 'error (tuple 'no-handler _)) 'ok)
    (other (error (tuple 'routed-to-revoked-agent other)))))

;; REQ-006/CON-006: producer authorization for the HTTP ingress — identity
;; (signature) is not authorization. authorize-id requires enrolled+active+
;; capable; active? requires enrolled+active.
(deftest producer-authorization-decision
  (start-stack)
  (ws-enroll #"prod-a" (list #"pd1"))
  ;; enrolled + active + granted → ok; granted-but-other-dialect → not-capable
  (is-equal 'ok                 (cbcl-authz:authorize-id #"prod-a" #"pd1"))
  (is-equal #(error not-capable) (cbcl-authz:authorize-id #"prod-a" #"pd2"))
  (is      (cbcl-authz:active? #"prod-a"))
  ;; never-enrolled producer is refused (TOFU grants nothing on the public door)
  (is-equal #(error unenrolled) (cbcl-authz:authorize-id #"ghost" #"pd1"))
  (is-not  (cbcl-authz:active? #"ghost"))
  ;; revoked after enrolment → refused
  (cbcl-auth-shell-registry:revoke #"prod-a")
  (is-equal #(error revoked) (cbcl-authz:authorize-id #"prod-a" #"pd1"))
  (is-not  (cbcl-authz:active? #"prod-a")))

;; CON-003: no capable agent for the dialect → a structured no-handler result
(deftest no-handler-when-no-capable-agent
  (start-stack)
  (case (submit! #"(lang nobody-speaks-this (ask @any \"go\"))" #"prod")
    ((tuple 'error (tuple 'no-handler dialect))
     (is-equal #"nobody-speaks-this" dialect))
    (other (error (tuple 'expected-no-handler other)))))

;; CON-003: a lease redispatched up to the fence cap is given up (inflight
;; cleared) AND a failure receipt is written for the producer to read back.
(deftest lease-sweep-gives-up-at-fence-cap
  (start-stack)
  (cbcl-agent-registry:register #"capq" (self) #"capq" (list #"cap-d"))
  (let ((receipt (ok-receipt
                   (submit! #"(lang cap-d (ask @any \"go\"))" #"capq"))))
    (is-equal 1 (cbcl-agent-registry:inflight-count #"capq"))
    ;; sweep more times than the default fence cap (5) → the lease is exhausted
    (lists:foreach
      (lambda (_) (gen_server:call 'cbcl-dispatcher (tuple 'sweep-leases 0)))
      (lists:seq 1 10))
    (is-equal 0 (cbcl-agent-registry:inflight-count #"capq"))
    ;; a failure terminal was written to the receipt
    (timer:sleep 20)
    (case (cbcl-storage:get-receipt receipt)
      ((tuple 'ok rows)
       (is (lists:any (lambda (row) (=:= (element 2 row) 'error)) rows)))
      (other (error (tuple 'no-failure-receipt other))))))

;; REQ-007: a terminal that OMITS :fence must be rejected (no leniency) — else
;; a superseded agent could bypass stale-fence rejection by dropping the field.
(deftest fence-omitting-terminal-rejected
  (start-stack)
  (cbcl-agent-registry:register #"fo" (self) #"fo" (list #"fo-d"))
  (let ((receipt (ok-receipt (submit! #"(lang fo-d (ask @any \"go\"))" #"prod"))))
    (is-equal 1 (cbcl-agent-registry:inflight-count #"fo"))
    ;; no :fence → rejected; receipt stays outstanding
    (cbcl-dispatcher:ack-terminal #"fo" (self)
      (map 'kind 'simple-message 'performative #"reply"
           'content (tuple 'string #"ok")
           'params (map #"thread" (tuple 'string receipt))))
    (timer:sleep 20)
    (is-equal 1 (cbcl-agent-registry:inflight-count #"fo"))
    ;; the correct-fence terminal satisfies it
    (cbcl-dispatcher:ack-terminal #"fo" (self)
      (map 'kind 'simple-message 'performative #"reply"
           'content (tuple 'string #"ok")
           'params (map #"thread" (tuple 'string receipt)
                        #"fence" (tuple 'integer 1))))
    (timer:sleep 20)
    (is-equal 0 (cbcl-agent-registry:inflight-count #"fo"))))

;; --------------------------------------------------------------------
;; NFR-002: routing-hub selection completes within 50ms p95 for a registry
;; of <= 1000 agents (SPEC-012 REQ-004 / NFR-002).
;; --------------------------------------------------------------------

(deftest nfr-002-selection-latency-1000-agents
  (start-stack)
  (lists:foreach
    (lambda (i)
      (let ((aid (integer_to_binary i)))
        (cbcl-agent-registry:register aid (self) aid (list #"load-d"))))
    (lists:seq 1 1000))
  (let* ((times  (lists:map
                   (lambda (_)
                     (let ((t0 (erlang:monotonic_time 'microsecond)))
                       (cbcl-agent-registry:select-agent #"load-d")
                       (- (erlang:monotonic_time 'microsecond) t0)))
                   (lists:seq 1 200)))
         (sorted (lists:sort times))
         (p95    (lists:nth (round (* 0.95 200)) sorted)))
    ;; 50 ms = 50000 us
    (is (< p95 50000))))

;; --------------------------------------------------------------------
;; TEST-005: optional :dialects advertisement on a routing hub records only
;; the AUTHORIZED subset; an agent advertising a dialect it is not granted is
;; refused that grant (not the connection). SPEC-012 REQ-005 / CON-004.
;; --------------------------------------------------------------------

(deftest advertisement-records-only-authorized-subset
  (start-stack)
  ;; partial-agent is enrolled for pub-d only, but advertises (pub-d secret-d)
  (ws-enroll #"partial-agent" (list #"pub-d"))
  (let ((`#(,_cctx ,state) (ws-connect #"partial-agent" #"(pub-d secret-d)")))
    ;; only the authorized dialect is registered in the connection state
    (is-equal (list #"pub-d") (mref state 'dialects))
    ;; routing honours the granted dialect ...
    (case (cbcl-agent-registry:select-agent #"pub-d")
      ((tuple 'ok aid _pid) (is-equal #"partial-agent" aid))
      (other                (error (tuple 'authorized-not-routable other))))
    ;; ... and drops the unauthorized one
    (case (cbcl-agent-registry:select-agent #"secret-d")
      ((tuple 'ok aid _pid) (error (tuple 'unauthorized-routable aid)))
      (_                     'ok))))

;; --------------------------------------------------------------------
;; regression: principal map (real ingress) should not crash render
;; --------------------------------------------------------------------

(deftest principal-as-auth-map-survives-meta-reply
  ;; The real HTTP ingress path passes a principal map #{id, iss, scope}
  ;; (cbcl-auth:authenticate's return value) — not a binary. The
  ;; dispatcher must extract the id before constructing CBCL reply
  ;; bytes; otherwise io_lib:format on the map crashes the dispatcher.
  (start-stack)
  (let* ((principal-map (map 'id    #"alice"
                             'iss   #"shared_secret:k1"
                             'scope (list #"agent")))
         (teach-bytes
           #"(meta (teach @router (define princ-test (cbcl) @author)))")
         (result (submit! teach-bytes principal-map)))
    (case result
      ((tuple 'ok receipt _seq _cap _to)
       (let* ((reply  (parse-reply receipt))
              (params (maps:get 'params reply)))
         (is-equal #"alice" (maps:get 'recipient reply))
         (is (is_binary (param-str params #"digest")))))
      (other (error (tuple 'unexpected-submit-result other))))))

;; --------------------------------------------------------------------
;; regression: keyword sexprs must round-trip through the renderer
;; --------------------------------------------------------------------

(deftest keyword-bearing-define-renders-canonically
  ;; cbcl-erl produces {keyword, <<"base">>} nodes for `:base` etc.
  ;; The renderer must emit `:base`, not the Erlang term form, so
  ;; the stored body parses as valid CBCL on teach-back.
  (start-stack)
  (let* ((teach-bytes
           #"(meta (teach @router (define kw-test :base cbcl :author @alice)))")
         (_teach (submit! teach-bytes #"author-1"))
         ;; Now query for it; the teach-back's stored body is parsed
         ;; through the same parser. If the renderer dropped keywords,
         ;; this parse fails.
         (query-bytes  #"(meta (query (speak? kw-test)))")
         (query-result (submit! query-bytes #"asker-1"))
         (query-receipt (ok-receipt query-result))
         (teach-back   (parse-reply query-receipt)))
    (is-equal 'meta-message (maps:get 'kind teach-back))
    (is-equal #"teach"      (maps:get 'operation teach-back))
    (is-equal #"kw-test"    (maps:get 'dialect_name teach-back))))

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
;; SPEC-009 slice 3 — list query and unsubscribe op
;; --------------------------------------------------------------------

(deftest slice-3-query-list-returns-known-dialect-names
  (start-stack)
  ;; Teach two dialects so list has multiple rows.
  (submit! #"(meta (teach @router (define foo (cbcl) @author)))" #"prod-a")
  (submit! #"(meta (teach @router (define bar (cbcl) @author)))" #"prod-b")
  (let* ((result  (submit! #"(meta (query (list)))" #"asker"))
         (receipt (ok-receipt result))
         (reply   (parse-reply receipt))
         (params  (maps:get 'params reply))
         (names   (param-str params #"names"))
         (count   (param-str params #"count")))
    (is-equal #"meta:query" (ok-capability result))
    (is-equal (tuple 'string #"ok") (maps:get 'content reply))
    (is (is_binary names))
    (is (>= (binary_to_integer count) 2))
    (is (=/= 'nomatch (binary:match names #"foo")))
    (is (=/= 'nomatch (binary:match names #"bar")))))

(deftest slice-3-query-list-rejects-arg-bearing-form
  (start-stack)
  ;; The parser's generic two-symbol query clause produces
  ;; query_type=#"list", dialect_name=#"foo" for `(query (list foo))`.
  ;; The dispatcher must reject this rather than silently returning
  ;; the full enumeration.
  (submit! #"(meta (teach @router (define foo (cbcl) @author)))" #"prod-a")
  (let* ((result  (submit! #"(meta (query (list foo)))" #"asker"))
         (receipt (ok-receipt result))
         (reply   (parse-reply receipt))
         (params  (maps:get 'params reply))
         (reason  (param-str params #"reason")))
    (is-equal (tuple 'string #"error") (maps:get 'content reply))
    (is-equal #"list-takes-no-arguments" reason)))

(deftest slice-3-meta-unsubscribe-parses
  ;; The wire form `(meta (unsubscribe))` must round-trip through the
  ;; parser to `{operation: "unsubscribe"}` so the WS layer's
  ;; handle-meta dispatch picks it up.
  (let ((parsed (cbcl-parser:parse-message #"(meta (unsubscribe))")))
    (case parsed
      ((tuple 'ok msg)
       (is-equal 'meta-message (maps:get 'kind msg))
       (is-equal #"unsubscribe" (maps:get 'operation msg)))
      (other
       (error (tuple 'unsubscribe-parse-failed other))))))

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

(defun recorder-loop (test-pid tag)
  ;; Quietly absorbs dispatched asks so the dispatcher's send doesn't
  ;; pile up in a dead mailbox. Forwards a tagged ping to the test pid
  ;; so the test can observe ordering if it wants.
  (receive
    ((tuple 'dispatch-ask receipt _bytes)
     (! test-pid (tuple 'recorder-got tag receipt))
     (recorder-loop test-pid tag))
    (_other
     (recorder-loop test-pid tag))
    (after 5000 'timeout)))

(defun subscriber-loop (test-pid)
  (receive
    ((tuple 'push-teach bytes)
     (! test-pid (tuple 'push-received bytes))
     (subscriber-loop test-pid))
    (_other
     (subscriber-loop test-pid))
    (after 5000 'timeout)))
