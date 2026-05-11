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
    (terminate 3)))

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
  ;; Subscribe is special — it must live here to capture the WS pid
  ;; (the subscription store needs the pid to push frames back).
  ;; Every other meta op (teach, query, define) flows through the
  ;; dispatcher so it can run against the dialect store / receipt log.
  (case (maps:get 'operation message 'undefined)
    (#"subscribe" (handle-subscribe message state))
    (_            (forward-to-dispatcher message bytes state))))

(defun forward-to-dispatcher (message bytes state)
  (let ((principal (maps:get 'principal state 'undefined)))
    ;; Fire-and-discard result — meta replies are written to the
    ;; receipt log by the dispatcher; the agent reads via /receipts.
    (catch (cbcl-dispatcher:submit message bytes principal #"ws-meta"))
    (tuple 'ok state)))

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

;; Unwrap AST-tagged string/list back to raw values.
(defun unwrap-string
  (((tuple 'string b)) b)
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
  (cbcl-storage:append-terminal kind message bytes)
  (cbcl-dispatcher:ack-terminal (maps:get 'agent-id state 'undefined) message)
  (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun format-error (reason)
  ;; TODO: build a proper (lang cbcl-router (error @<sender> "<reason>")) frame.
  (iolist_to_binary
    (list #"(lang cbcl-router (error @router \"" reason #"\"))")))
