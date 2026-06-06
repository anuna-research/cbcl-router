;;;; Cowboy WebSocket handler for /agent/v1.
;;;;
;;;; Each connected agent lives in its own BEAM process. The process
;;;; is spawned by Cowboy on upgrade, registers with the agent
;;;; registry on `hello`, and dies cleanly on disconnect — at which
;;;; point cbcl-agent-registry removes it and cbcl-dispatcher's
;;;; supervision task will redispatch any in-flight work (TODO:
;;;; SPEC-001 REQ-011).
;;;;
;;;; This is the shape of the system where the per-process model
;;;; actually earns its keep — one WebSocket = one process =
;;;; crash-isolated, GC-isolated, killable individually.

(defmodule cbcl-agent-ws
  (export
    (init 2)
    (websocket_init 1)
    (websocket_handle 2)
    (websocket_info 2)
    (terminate 3)
    ;; signed-member wire (SPEC-012)
    (new-conn-ctx 3)
    (gen-conn-nonce 0)
    (verify-frame 2)
    (verify-hello 2)))

;; State is a map: #{principal, agent-id, dialects}
;; SPEC-009: capability and dialect are collapsed — an agent
;; declares the dialects it can perform and the dispatcher routes
;; frames by dialect identity.

(defun new-state (principal)
  (map 'principal    principal
       'agent-id     'undefined
       'dialects     '()))

;; --------------------------------------------------------------------
;; Cowboy callbacks
;; --------------------------------------------------------------------

(defun init (req _opts)
  (case (cbcl-auth:authenticate req)
    ((tuple 'ok principal)
     (tuple 'cowboy_websocket req (new-state principal)))
    ((tuple 'error _reason)
     (let ((req1 (cowboy_req:reply 401 req)))
       (tuple 'ok req1 'auth-failed)))))

(defun websocket_init (state)
  ;; Connection upgraded. Expect the first frame to be a hello.
  (tuple 'ok state))

(defun websocket_handle
  (((tuple 'binary bytes) state)
   (handle-frame bytes state))
  (((tuple 'text bytes) state)
   ;; Text frames accepted for dev convenience; production is binary.
   (handle-frame bytes state))
  (('ping state)
   (tuple 'ok state))
  ((_ state)
   (tuple 'ok state)))

(defun websocket_info
  (((tuple 'dispatch-ask receipt-id ask-bytes) state)
   (logger:info "websocket_info dispatch-ask: receipt=~s" (list receipt-id))
   ;; Cowboy 2.x: {Commands, State} where Commands is a list of frames.
   (tuple (list (tuple 'binary ask-bytes)) state))
  (((tuple 'push-teach bytes) state)
   ;; SPEC-009 slice 2: a dialect the agent subscribed to was just
   ;; taught to the router. Send the teach frame through verbatim so
   ;; the agent can parse the inner define and install.
   (tuple (list (tuple 'binary bytes)) state))
  ((info state)
   (logger:info "websocket_info other: ~p" (list info))
   (tuple 'ok state)))

(defun terminate (_reason _req state)
  (case (maps:get 'agent-id state 'undefined)
    ('undefined 'ok)
    (agent-id
     (cbcl-agent-registry:deregister agent-id)
     'ok)))

;; --------------------------------------------------------------------
;; signed-member wire verification (SPEC-012 REQ-001 / per-frame-verify-ws)
;; --------------------------------------------------------------------

;; Per-connection verification context. `pubkey` is 'undefined until the
;; signed hello binds the agent's key; `conn_nonce` is the server-issued,
;; socket-bound nonce folded into every frame's signature (REQ-001 (d)).
(defun new-conn-ctx (hub-id conn-nonce pubkey)
  (map 'hub_id     hub-id
       'conn_nonce conn-nonce
       'pubkey     pubkey
       'last_seq   0))

;; Server-issued connection nonce: CSPRNG, 128-bit, unique and unpredictable
;; per connection (REQ-001 (d)). Folded into every frame's signature; the agent
;; echoes it via the signed envelope, proving freshness + possession at connect.
(defun gen-conn-nonce ()
  (crypto:strong_rand_bytes 16))

;; Verify one inbound wire frame against the connection context, composing the
;; pure policy core with the real Ed25519 verify and the real CBCL recipient
;; extraction. -> {ok, #{seq, payload, sig, recipient}, NewCtx} | {error, Reason}
(defun verify-frame (ctx wire)
  (cbcl-frame-verify:verify-inbound
    ctx wire
    (lambda (pk env sig) (cbcl-crypto-ed25519:verify pk env sig))
    (lambda (payload)    (cbcl-frame-recipient:extract payload))))

;; Verify the connecting agent's signed hello: extract the advertised Ed25519
;; key, bind it into the context, and verify the hello's own signature over the
;; conn_nonce envelope — connect-time proof-of-possession (REQ-001 (d)). An
;; agent that advertises a key it does not hold, or replays a hello signed for a
;; different conn_nonce, fails here.
;; -> {ok, #{pubkey, agent-id, dialects, seq, recipient}, NewCtx} | {error, Reason}
(defun verify-hello (ctx wire)
  (case (cbcl-signed-frame:decode wire)
    ((tuple 'ok decoded)
     (case (cbcl-hello:fields (mref decoded 'payload))
       ((tuple 'ok hf)
        (let ((ctx-keyed (mset ctx 'pubkey (mref hf 'pubkey))))
          (case (verify-frame ctx-keyed wire)
            ((tuple 'ok frame nctx)
             (tuple 'ok
                    (maps:merge hf (map 'seq       (mref frame 'seq)
                                        'recipient (mref frame 'recipient)))
                    nctx))
            (err err))))
       (err err)))
    ((tuple 'error reason) (tuple 'error reason))))

;; --------------------------------------------------------------------
;; frame handling
;; --------------------------------------------------------------------

(defun handle-frame (bytes state)
  (case (cbcl-parser:parse-message bytes)
    ((tuple 'ok message)
     (handle-message message bytes state))
    ((tuple 'error _reason)
     ;; Malformed frame → send error frame, keep connection open.
     (let ((err-bytes (format-error #"malformed-cbcl")))
       (tuple (list (tuple 'binary err-bytes)) state)))))

(defun handle-message (message bytes state)
  ;; For `(lang X (perf @router "verb" :kw val ...))` the dialect-
  ;; message is unwrapped into message; its :message holds the
  ;; simple-message. When the frame is `(lang ..)` we descend.
  ;; SPEC-009 slice 2: a meta-message subscribes the agent's WS pid
  ;; for dialect-push announcements — must be handled here (not at
  ;; the dispatcher) because we need the connected pid.
  (case (maps:get 'kind message 'unknown)
    ('meta-message (handle-meta message bytes state))
    (_
     (let ((inner (maps:get 'message message message)))
       (let ((performative (maps:get 'performative inner 'undefined))
             (content      (maps:get 'content      inner 'undefined)))
         (case performative
           (#"tell"
            (case content
              ((tuple 'string #"hello")     (handle-hello inner state))
              ((tuple 'string #"progress")  (handle-tell inner bytes state))
              ((tuple 'string #"heartbeat") (tuple 'ok state))
              (_                             (tuple 'ok state))))
           (#"reply"  (handle-terminal 'reply inner bytes state))
           (#"error"  (handle-terminal 'error inner bytes state))
           (_         (tuple 'ok state))))))))

(defun handle-meta (message bytes state)
  ;; Subscribe / unsubscribe are special — they must live here to act
  ;; on the WS pid's subscription entry. Every other meta op (teach,
  ;; query, define) flows through the dispatcher so it can run against
  ;; the dialect store / receipt log.
  (case (maps:get 'operation message 'undefined)
    (#"subscribe"   (handle-subscribe message state))
    (#"unsubscribe" (handle-unsubscribe state))
    (_              (forward-to-dispatcher message bytes state))))

(defun forward-to-dispatcher (message bytes state)
  ;; The dispatcher handles meta-teach / meta-query synchronously
  ;; against the dialect store and writes both the ask and the
  ;; synthesised reply into the receipt log before returning. To
  ;; keep the WebSocket flow self-contained (no separate HTTP poll
  ;; required), collect the reply bytes from storage and emit them
  ;; back as WS frames in the same turn.
  ;;
  ;; Reply addressing: the auth principal and the agent's
  ;; self-chosen hello name can diverge (one session, one
  ;; credential, free choice of agent-id). Subscription pushes use
  ;; agent-id as the recipient; inline meta replies must do the
  ;; same, otherwise the agent receives `(reply @<principal-id> ...)`
  ;; addressed to an identity its peers don't know.
  (let* ((principal (maps:get 'principal state 'undefined))
         (agent-id  (maps:get 'agent-id  state 'undefined))
         (reply-to  (case agent-id
                      ('undefined principal)
                      (id         id))))
    (case (catch (cbcl-dispatcher:submit message bytes principal
                                          #"ws-meta" reply-to))
      ((tuple 'ok receipt-id _seq _cap _to)
       (case (collect-reply-bytes receipt-id)
         (() (tuple 'ok state))
         (frames
          (tuple (lists:map (lambda (b) (tuple 'binary b)) frames)
                 state))))
      (_ (tuple 'ok state)))))

(defun collect-reply-bytes (receipt-id)
  ;; Pull every non-ask row for the receipt, ordered by seq. For
  ;; router-handled meta verbs that's exactly the synthesised reply
  ;; (one row); a future multi-frame reply (e.g. streaming) would
  ;; surface here automatically.
  (case (cbcl-storage:get-receipt receipt-id)
    ((tuple 'ok rows)
     (let ((sorted (lists:keysort 1 rows)))
       (lists:filtermap
         (lambda (row)
           (case (element 2 row)
             ('ask 'false)
             (_    (tuple 'true (element 3 row)))))
         sorted)))
    (_ '())))

(defun handle-subscribe (message state)
  (let ((agent-id (maps:get 'agent-id state 'undefined))
        (pattern  (maps:get 'pattern message #"*")))
    (case agent-id
      ('undefined
       ;; subscribe before hello — keep alive but ignore.
       (tuple 'ok state))
      (_
       (cbcl-subscription-store:subscribe agent-id (self) pattern)
       (tuple 'ok state)))))

(defun handle-unsubscribe (state)
  ;; SPEC-009 slice 3. Drop the agent's subscription explicitly while
  ;; keeping the WebSocket alive. No-op before hello or for an agent
  ;; that never subscribed. Like subscribe, this meta op is silent; a
  ;; stale-pid store result means this WS no longer owns the row.
  (let ((agent-id (maps:get 'agent-id state 'undefined)))
    (case agent-id
      ('undefined (tuple 'ok state))
      (_
       (cbcl-subscription-store:unsubscribe agent-id (self))
       (tuple 'ok state)))))

(defun handle-hello (message state)
  ;; SPEC-009: hello carries `dialects` only. Older clients sending
  ;; `capabilities` have that field silently ignored — the dispatcher
  ;; no longer routes on per-verb capability strings.
  (let* ((params       (maps:get 'params message (map)))
         (agent-id     (unwrap-string (maps:get #"agent-id" params #"unknown")))
         (dialects     (unwrap-list   (maps:get #"dialects" params '())))
         (principal    (maps:get 'principal state 'undefined)))
    (cbcl-agent-registry:register agent-id (self) principal dialects)
    (tuple 'ok (maps:merge state
                 (map 'agent-id agent-id
                      'dialects dialects)))))

;; Unwrap AST-tagged string-or-symbol/list back to raw values.
;; cbcl-erl tags `(arena-v1 ...)` items as {symbol, ...} and
;; `("arena-v1" ...)` items as {string, ...}. Both should produce the
;; same binary so register stores routable dialect names regardless of
;; whether the client quoted them.
(defun unwrap-string
  (((tuple 'string b)) b)
  (((tuple 'symbol b)) b)
  ((other) other))

(defun unwrap-list
  (((cons 'list items)) (lists:map #'unwrap-string/1 items))
  ((other) other))

(defun handle-tell (message bytes state)
  ;; Progress tell — persist and fan out to subscribers (stubbed).
  (cbcl-storage:append-tell message bytes)
  (tuple 'ok state))

(defun handle-terminal (kind message bytes state)
  ;; Agent has completed (or errored out on) a dispatched ask.
  ;; Pass self() so the dispatcher can reject terminals from a stale
  ;; pid for the same agent-id (e.g. an old session whose row was
  ;; replaced when the agent reconnected).
  (cbcl-storage:append-terminal kind message bytes)
  (cbcl-dispatcher:ack-terminal (maps:get 'agent-id state 'undefined)
                                (self) message)
  (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun format-error (reason)
  ;; TODO: build a proper (lang cbcl-router (error @<sender> "<reason>")) frame.
  (iolist_to_binary
    (list #"(lang cbcl-router (error @router \"" reason #"\"))")))
