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

;; State is a map: #{principal, agent-id, capabilities, dialects}

(defun new-state (principal)
  (map 'principal    principal
       'agent-id     'undefined
       'capabilities '()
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
   ;; Dispatcher has selected this agent for an ask. Forward.
   (tuple 'reply (list (tuple 'binary ask-bytes)) state))
  ((_info state)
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
     ;; Malformed frame → close with error.
     (let ((err-bytes (format-error #"malformed-cbcl")))
       (tuple 'reply (list (tuple 'binary err-bytes))
              state 'hibernate)))))

(defun handle-message (message _bytes state)
  (let ((performative (maps:get 'performative message 'undefined))
        (content      (maps:get 'content      message 'undefined)))
    (case performative
      (#"hello"
       (handle-hello message state))
      (#"reply"
       (handle-terminal 'reply message state))
      (#"error"
       (handle-terminal 'error message state))
      (#"tell"
       (handle-tell message state))
      (_
       ;; Unknown performative → error back, stay connected.
       (tuple 'ok state)))))

(defun handle-hello (message state)
  (let* ((params       (maps:get 'params message (map)))
         (agent-id     (maps:get #"agent-id" params #"unknown"))
         (capabilities (maps:get #"capabilities" params '()))
         (dialects     (maps:get #"dialects" params '()))
         (principal    (maps:get 'principal state 'undefined)))
    (cbcl-agent-registry:register agent-id (self) principal
                                  capabilities dialects)
    (tuple 'ok (maps:merge state
                 (map 'agent-id     agent-id
                      'capabilities capabilities
                      'dialects     dialects)))))

(defun handle-tell (message state)
  ;; Progress tell — persist and fan out to subscribers (stubbed).
  (cbcl-storage:append-tell message)
  (tuple 'ok state))

(defun handle-terminal (kind message state)
  ;; Agent has completed (or errored out on) a dispatched ask.
  (cbcl-storage:append-terminal kind message)
  (cbcl-dispatcher:ack-terminal (maps:get 'agent-id state 'undefined) message)
  (tuple 'ok state))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun format-error (reason)
  ;; TODO: build a proper (lang cbcl-router (error @<sender> "<reason>")) frame.
  (iolist_to_binary
    (list #"(lang cbcl-router (error @router \"" reason #"\"))")))
