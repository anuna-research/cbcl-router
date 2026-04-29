;;;; OTP application entry point for cbcl-lfe-router.
;;;;
;;;; On start: bring up the supervisor tree, then attach the Cowboy
;;;; HTTP + WebSocket listener. On stop: tear down the listener.

(defmodule cbcl-router-app
  (behaviour application)
  (export
    (start 2)
    (stop 1)))

;; --------------------------------------------------------------------
;; application callbacks
;; --------------------------------------------------------------------

(defun start (_type _args)
  (load-env-overrides)
  ;; Mnesia disc schema must exist before the registry / mnemonic-store
  ;; / audit-log workers start, otherwise their disc_copies create_table
  ;; calls abort with bad_type on a clean named release node.
  (cbcl-auth-shell-mnesia:ensure-disc-schema)
  (let* ((port (application:get_env 'cbcl_router 'http_port 18080))
         (dispatch (cowboy_router:compile
                    (list (tuple '_
                            (list
                              (tuple "/ingress/v1/messages"
                                     'cbcl-ingress-handler '())
                              (tuple "/agent/v1"
                                     'cbcl-agent-ws '())
                              (tuple "/receipts/:receipt_id"
                                     'cbcl-receipt-handler '())
                              (tuple "/auth/v1/challenge"
                                     'cbcl-auth-shell-http-handler '())
                              (tuple "/auth/v1/verify"
                                     'cbcl-auth-shell-http-handler '())
                              (tuple "/auth/v1/router-pubkey"
                                     'cbcl-auth-shell-http-handler '())
                              (tuple "/auth/v1/enroll/initiate"
                                     'cbcl-auth-shell-ws-handler '())
                              (tuple "/admin/v1/mnemonic"
                                     'cbcl-auth-shell-admin-handler '())
                              (tuple "/admin/v1/revoke"
                                     'cbcl-auth-shell-admin-handler '())
                              (tuple "/admin/v1/agents"
                                     'cbcl-auth-shell-admin-handler '())
                              (tuple "/metrics"
                                     'cbcl-auth-shell-metrics-handler '())
                              (tuple "/healthz"
                                     'cbcl-health-handler '(healthz))
                              (tuple "/readyz"
                                     'cbcl-health-handler '(readyz)))))))
         (sup-result (cbcl-router-sup:start_link)))
    (case sup-result
      ((tuple 'ok sup-pid)
       ;; Register Prometheus metrics before accepting traffic so the first
       ;; observation can't lose a counter to declare-after-inc races.
       (cbcl-auth-shell-observability:setup)
       ;; Bootstrap admin must be registered before accepting requests (REQ-013).
       (case (cbcl-auth-shell-bootstrap-admin:init)
         ('ok
          (cowboy:start_clear 'cbcl-router-http
            (list (tuple 'port port))
            (map 'env (map 'dispatch dispatch)))
          (io:format "cbcl-lfe-router listening on 0.0.0.0:~w~n" (list port))
          (tuple 'ok sup-pid))
         ((tuple 'error reason)
          (tuple 'error reason))))
      (other other))))

;; Allow ops-time overrides via env vars so the release can read
;; Fly/Cloudflare secrets without baking them into the image.
(defun load-env-overrides ()
  (case (os:getenv "CBCL_HTTP_PORT")
    ('false 'ok)
    (port-str
     (application:set_env 'cbcl_router 'http_port
                          (list_to_integer port-str))))
  ;; SPEC-008 REQ-003: parser_backend = nif | lfe | both. Env-var override
  ;; lets operators flip the cutover without editing sys.config + redeploying.
  (case (os:getenv "CBCL_PARSER_BACKEND")
    ('false 'ok)
    (str
     (case (string:lowercase str)
       ("nif"  (application:set_env 'cbcl_router 'parser_backend 'nif))
       ("lfe"  (application:set_env 'cbcl_router 'parser_backend 'lfe))
       ("both" (application:set_env 'cbcl_router 'parser_backend 'both))
       (other (io:format "WARN: ignoring CBCL_PARSER_BACKEND=~s (expected nif|lfe|both)~n"
                         (list other))))))
  (case (os:getenv "CBCL_SECRETS_JSON")
    ('false 'ok)
    (json-str
     (case (catch (jsx:decode (list_to_binary json-str)
                              (list (tuple 'return_maps 'true))))
       (entries (when (is_list entries))
        (let ((keys (lists:map #'secret-map->tuple/1 entries)))
          (application:set_env 'cbcl_router 'shared_secret_keys keys)
          (io:format "loaded ~p shared-secret keys from env~n"
                     (list (length keys)))))
       (_
        (io:format "WARN: CBCL_SECRETS_JSON failed to parse; ignoring~n"
                   '()))))))

(defun secret-map->tuple (m)
  (tuple
    (maps:get #"key_id" m #"")
    (maps:get #"secret" m #"")
    (maps:get #"principal_id" m #"")
    (maps:get #"scopes" m '())))

(defun stop (_state)
  (cowboy:stop_listener 'cbcl-router-http)
  'ok)
