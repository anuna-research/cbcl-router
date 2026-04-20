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
                              (tuple "/healthz"
                                     'cbcl-health-handler '(healthz))
                              (tuple "/readyz"
                                     'cbcl-health-handler '(readyz)))))))
         (sup-result (cbcl-router-sup:start_link)))
    (case sup-result
      ((tuple 'ok sup-pid)
       (cowboy:start_clear 'cbcl-router-http
         (list (tuple 'port port))
         (map 'env (map 'dispatch dispatch)))
       (io:format "cbcl-lfe-router listening on 127.0.0.1:~w~n" (list port))
       (tuple 'ok sup-pid))
      (other other))))

(defun stop (_state)
  (cowboy:stop_listener 'cbcl-router-http)
  'ok)
