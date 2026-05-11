;;;; OTP application entry point for cbcl-router.
;;;;
;;;; On start: bring up the supervisor tree, then attach the Cowboy
;;;; HTTP + WebSocket listener. On stop: tear down the listener.

(defmodule cbcl-router-app
  (behaviour application)
  (export
    (start 2)
    (stop 1)
    (teach-bundled-cbcl-router-dialect 0)))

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
       ;; SPEC-008 OBS-003: log the cbcl-erl NIF identity at boot. If
       ;; parser_backend=lfe and the NIF was never loaded by another caller,
       ;; cbcl_erl:versions/0 raises nif_not_loaded — caught and skipped.
       (log-cbcl-erl-identity)
       ;; SPEC-009 slice 3: teach the bundled cbcl-router dialect into
       ;; the dialect store so subscribers (and `speak? cbcl-router`
       ;; queries) discover the router's own protocol surface. Best-
       ;; effort: a missing or malformed file is logged and the boot
       ;; continues.
       (teach-bundled-cbcl-router-dialect)
       ;; Bootstrap admin must be registered before accepting requests (REQ-013).
       (case (cbcl-auth-shell-bootstrap-admin:init)
         ('ok
          (cowboy:start_clear 'cbcl-router-http
            (list (tuple 'port port))
            (map 'env (map 'dispatch dispatch)))
          (io:format "cbcl-router listening on 0.0.0.0:~w~n" (list port))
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

(defun log-cbcl-erl-identity ()
  ;; SPEC-008 OBS-003. cbcl_erl:versions/0 returns
  ;; {CbclRsGitRevision, CbclCoreVersion, CbclErlVersion}. Hash the loaded
  ;; libcbcl_erl binary so operators can spot a stale .so vs the recorded
  ;; cbcl-rs revision. Best-effort: failures are logged at warning level
  ;; so a missing/unloadable NIF doesn't block boot.
  (case (catch (cbcl_erl:versions))
    ((tuple sha core erl)
     (let ((nif-sha (cbcl-erl-binary-sha)))
       (logger:info
         "cbcl_erl loaded cbcl_rs_sha=~s cbcl_core_version=~s cbcl_erl_version=~s nif_sha256=~s"
         (list sha core erl nif-sha))))
    (other
     (logger:warning "cbcl_erl identity unavailable: ~p" (list other)))))

(defun cbcl-erl-binary-sha ()
  (case (catch
          (let ((path (filename:join (code:priv_dir 'cbcl_router) "libcbcl_erl.so")))
            (case (file:read_file path)
              ((tuple 'ok bytes)
               (binary:encode_hex
                 (crypto:hash 'sha256 bytes)
                 'lowercase))
              (_ #"unavailable"))))
    (b (when (is_binary b)) b)
    (_ #"unavailable")))

;; SPEC-009 slice 3. Read `priv/dialects/cbcl-router.cbcl`, wrap as a
;; `(meta (teach @router ...))` so the parser produces the same shape
;; the dispatcher's teach path consumes, and call the store directly.
;; Best-effort: any failure logs at warning and boot continues — a
;; missing dialect file only means the cbcl-router protocol surface
;; is not pre-published; agents can still teach it themselves.
(defun teach-bundled-cbcl-router-dialect ()
  (case (bundled-dialect-path)
    ((tuple 'ok path)
     (case (file:read_file path)
       ((tuple 'ok define-bytes)
        (teach-bundled-dialect-bytes define-bytes))
       ((tuple 'error reason)
        (logger:warning "bundled cbcl-router dialect not loaded path=~s reason=~p"
                        (list path reason)))))
    ((tuple 'error reason)
     (logger:warning "bundled cbcl-router dialect priv_dir unavailable: ~p"
                     (list reason)))))

(defun bundled-dialect-path ()
  (case (code:priv_dir 'cbcl_router)
    ((tuple 'error reason)
     (tuple 'error reason))
    (priv-dir (when (is_list priv-dir))
     (tuple 'ok (filename:join
                  (list priv-dir "dialects" "cbcl-router.cbcl"))))
    (other
     (tuple 'error (tuple 'unexpected-priv-dir other)))))

(defun teach-bundled-dialect-bytes (define-bytes)
  (let ((wrapped (iolist_to_binary
                   (list #"(meta (teach @router " define-bytes #"))"))))
    (case (cbcl-parser:parse-message wrapped)
      ((tuple 'ok msg)
       (let ((name  (maps:get 'dialect_name msg 'undefined))
             (inner (maps:get 'inner msg 'undefined)))
         (case (tuple name inner)
           ((tuple 'undefined _)
            (logger:warning "bundled cbcl-router dialect missing name" '()))
           ((tuple _ 'undefined)
            (logger:warning "bundled cbcl-router dialect missing body" '()))
           (_
            (case (cbcl-dialect-store:teach name inner #"router")
              ((tuple 'ok digest)
               (logger:info "bundled cbcl-router dialect taught name=~s digest=~s"
                            (list name digest)))
              (other
               (logger:warning "bundled cbcl-router dialect teach failed: ~p"
                               (list other))))))))
      ((tuple 'error reason)
       (logger:warning "bundled cbcl-router dialect parse failed: ~p"
                       (list reason))))))

(defun stop (_state)
  (cowboy:stop_listener 'cbcl-router-http)
  'ok)
