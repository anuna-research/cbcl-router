;;;; SPEC-011 HTTP-layer integration tests.
;;;;
;;;; Spins up a cowboy listener on an ephemeral port and drives real
;;;; HTTP requests via httpc. Asserts on:
;;;;
;;;;   - 202 Location header presence and value
;;;;   - 202 absence of long-cache Cache-Control (NFR-002 v0.2.0)
;;;;   - 202 body shape (idempotent_replay, status, capability, etc.)
;;;;   - 400 invalid-idempotency-key body matches the shared constant
;;;;   - 409 cross-principal-collision body matches the shared constant
;;;;   - Content-Type headers correct on each branch
;;;;
;;;; These are the tests the adversarial review flagged as missing in
;;;; v0.1 (S3 BLOCKING: no HTTP-layer wire tests).

(defmodule cbcl-ingress-http-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun TEST-DIALECT () #"test-d")
(defun SINK-AGENT-ID () #"test-sink-agent")
(defun SHARED-SECRET-KEY-ID () #"test-key")
(defun SHARED-SECRET-VALUE  () #"test-secret-value-must-be-stable")
(defun AUTH-HEADER ()
  (binary_to_list
    (iolist_to_binary
      (list #"Bearer shr_" (SHARED-SECRET-KEY-ID) #"."
            (SHARED-SECRET-VALUE)))))

;; --------------------------------------------------------------------
;; HTTP wire assertions
;; --------------------------------------------------------------------

(deftest http-202-has-location-header-and-no-long-cache
  ;; SPEC-011/REQ-004 + NFR-002 v0.2.0
  (start-stack)
  (let* ((url    (ingress-url))
         (body   "(lang test-d (ask @any \"go\"))")
         (key    "K-http-202")
         (resp   (http-post url body key)))
    (case resp
      ((tuple 'ok 202 headers resp-body)
       ;; Location header points at the receipt URI
       (case (header-value headers "location")
         ('not-found (error 'location-header-missing))
         (loc
          (let ((loc-list (binary_to_list (to-binary loc))))
            ;; Format match. Permissive on hex casing because
            ;; crypto:encode_hex's default has changed across OTP
            ;; versions.
            (is (=:= 'match
                     (case (re:run loc-list
                                    "^/receipts/v1/rcp-[0-9A-Fa-f]+$")
                       ('nomatch 'no)
                       (_         'match))))
            ;; Live-route check: the Location URL must actually resolve.
            ;; A prior round of this spec issued a Location at a path
            ;; the route table did not register, so the regex passed
            ;; but real producers hit 404. Closing the loop.
            (let ((full-url
                    (lists:flatten
                      (io_lib:format "http://127.0.0.1:~w~s"
                                     (list (persistent_term:get (PORT-AGENT))
                                           loc-list)))))
              (case (httpc:request 'get
                      (tuple full-url
                             (list (tuple "authorization" (AUTH-HEADER))))
                      (list (tuple 'timeout 5000)) (list))
                ((tuple 'ok (tuple (tuple _ get-status _) _gh _gb))
                 (is (orelse (=:= get-status 200)
                             (=:= get-status 404))) ;; 404 OK only if route truly missing
                 (is-equal 200 get-status))
                (other (error (tuple 'location-get-failed other))))))))
       ;; NO long-cache Cache-Control header per NFR-002 v0.2.0. If
       ;; Cache-Control is emitted at all, it MUST NOT carry max-age >
       ;; 60s — we accept short caches (e.g., "no-cache", "no-store",
       ;; "max-age=0") which won't disrupt the retention semantics. The
       ;; simplest invariant is "no `max-age=` substring with a non-zero
       ;; value." Use a string search; precise parsing is overkill.
       (case (header-value headers "cache-control")
         ('not-found 'ok)
         (cc
          (let ((cc-bin (to-binary cc)))
            ;; The byte sequence "max-age=" followed by a digit > 0
            ;; means a cacheable response. Any "max-age=0" or absent
            ;; max-age is fine.
            (is (=:= 'nomatch
                     (binary:match cc-bin
                       (list #"max-age=1" #"max-age=2" #"max-age=3"
                             #"max-age=4" #"max-age=5" #"max-age=6"
                             #"max-age=7" #"max-age=8" #"max-age=9")))))))
       ;; Content-Type is application/json
       (is-equal "application/json"
                 (header-value headers "content-type"))
       ;; Body has the expected shape
       (let ((parsed (jsx:decode (to-binary resp-body))))
         (is-equal 'false (maps:get #"idempotent_replay" parsed))
         (is-equal #"dispatched" (maps:get #"status" parsed))
         (is (is_binary (maps:get #"receipt_id" parsed)))
         (is (is_binary (maps:get #"capability" parsed)))
         (is-equal #"test-d:go" (maps:get #"capability" parsed))))
      (other (error (tuple 'unexpected-response other))))))

(deftest http-202-replay-shows-true-and-current-status
  (start-stack)
  (let* ((url    (ingress-url))
         (body   "(lang test-d (ask @any \"go\"))")
         (key    "K-http-replay"))
    (let ((first  (http-post url body key))
          (second (http-post url body key)))
      (case (tuple first second)
        ((tuple
           (tuple 'ok 202 _h1 b1)
           (tuple 'ok 202 _h2 b2))
         (let* ((p1 (jsx:decode (to-binary b1)))
                (p2 (jsx:decode (to-binary b2))))
           (is-equal (maps:get #"receipt_id" p1)
                     (maps:get #"receipt_id" p2))
           (is-equal 'false (maps:get #"idempotent_replay" p1))
           (is-equal 'true  (maps:get #"idempotent_replay" p2))))
        (other (error (tuple 'unexpected other)))))))

(deftest http-400-invalid-idempotency-key
  ;; SPEC-011/REQ-001 + CON-001 400 path. Also covers TEST-002
  ;; negative-output: an invalid key MUST NOT create a receipt row.
  (start-stack)
  (let* ((url           (ingress-url))
         (body          "(lang test-d (ask @any \"go\"))")
         (rows-before   (ets:info 'cbcl-messages 'size))
         (idem-before   (ets:info 'cbcl-idempotency-index 'size))
         (resp          (http-post url body "")))          ;; empty key invalid
    (case resp
      ((tuple 'ok 400 headers resp-body)
       (is-equal "application/problem+json"
                 (header-value headers "content-type"))
       (is-equal (binary_to_list
                   (cbcl-ingress-handler:invalid-idempotency-key-body))
                 resp-body)
       ;; TEST-002 negative-output: neither the receipt log nor the
       ;; idempotency index grew. The rejection happens before any
       ;; storage write.
       (is-equal rows-before (ets:info 'cbcl-messages 'size))
       (is-equal idem-before (ets:info 'cbcl-idempotency-index 'size)))
      (other (error (tuple 'unexpected-response other))))))

(deftest http-409-cross-principal-collision
  ;; SPEC-011/REQ-003 case 2 + CON-001 409 path
  (start-stack)
  (let* ((url    (ingress-url))
         (body   "(lang test-d (ask @any \"go\"))")
         (key    "K-http-409"))
    ;; First submission from "alice" via the test shared-secret bearer.
    (http-post url body key)
    ;; Second submission must come from a DIFFERENT principal. We use
    ;; a second shared-secret key registered against a different
    ;; principal id — set up in start-stack below.
    (let ((resp (http-post-as url body key (alt-auth-header))))
      (case resp
        ((tuple 'ok 409 headers resp-body)
         (is-equal "application/problem+json"
                   (header-value headers "content-type"))
         (is-equal (binary_to_list
                     (cbcl-ingress-handler:idempotency-conflict-body))
                   resp-body)
         ;; Verify NO information leak in the body.
         (is (=:= 'nomatch (binary:match (to-binary resp-body) #"rcp-")))
         (is (=:= 'nomatch (binary:match (to-binary resp-body) #"alice"))))
        (other (error (tuple 'unexpected-response other)))))))

;; --------------------------------------------------------------------
;; Setup
;; --------------------------------------------------------------------

(defun PORT-AGENT () 'cbcl-test-port-agent)

(defun start-stack ()
  (application:ensure_all_started 'inets)
  (application:ensure_all_started 'cowboy)
  (configure-auth)
  (ensure-router-stack-started)
  (ensure-sink-registered)
  (ensure-listener-started))

(defun configure-auth ()
  ;; Install two shared-secret keys (tuple shape: {key_id, secret,
  ;; principal_id, scopes}) — one for "alice" (default) and one for
  ;; "bob" so we can test cross-principal collisions.
  (application:set_env 'cbcl_router 'shared_secret_keys
    (list
      (tuple (SHARED-SECRET-KEY-ID) (SHARED-SECRET-VALUE)
             #"alice" (list #"agent"))
      (tuple #"test-key-bob" #"bob-secret-stable"
             #"bob"   (list #"agent")))))

(defun ensure-router-stack-started ()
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

(defun ensure-sink-registered ()
  (case (cbcl-agent-registry:find-by-id (SINK-AGENT-ID))
    ((tuple 'ok _aid _pid) 'ok)
    ((tuple 'error 'no-agent)
     (let ((pid (spawn (lambda () (sink-loop)))))
       (cbcl-agent-registry:register
         (SINK-AGENT-ID) pid #"test-principal"
         (list (TEST-DIALECT)))))))

(defun sink-loop ()
  (receive (_ (sink-loop)) (after 60000 'timeout)))

(defun ensure-listener-started ()
  (case (whereis-ref 'cbcl-test-http)
    ('undefined
     (let* ((dispatch
              (cowboy_router:compile
                (list (tuple '_
                        (list
                          (tuple "/ingress/v1/messages"
                                 'cbcl-ingress-handler '())
                          (tuple "/receipts/v1/:receipt_id"
                                 'cbcl-receipt-handler '())
                          (tuple "/receipts/:receipt_id"
                                 'cbcl-receipt-handler '()))))))
            (result
              (cowboy:start_clear
                'cbcl-test-http
                (list (tuple 'port 0))    ;; ephemeral port
                (map 'env (map 'dispatch dispatch)))))
       (case result
         ((tuple 'ok _pid)
          (let ((port (ranch:get_port 'cbcl-test-http)))
            (persistent_term:put (PORT-AGENT) port)
            'ok))
         (other (error (tuple 'listener-start-failed other))))))
    (_ 'ok)))

(defun whereis-ref (name)
  (case (catch (ranch_server:get_listener_sup name))
    ((tuple 'EXIT _) 'undefined)
    (_pid 'started)))

(defun ingress-url ()
  (let ((port (persistent_term:get (PORT-AGENT))))
    (lists:flatten
      (io_lib:format "http://127.0.0.1:~w/ingress/v1/messages"
                     (list port)))))

(defun http-post (url body idem-key)
  (http-post-as url body idem-key (AUTH-HEADER)))

(defun http-post-as (url body idem-key auth)
  (let* ((headers (lists:filter
                    (lambda (h) (=/= h 'skip))
                    (list
                      (tuple "authorization" auth)
                      (case idem-key
                        ("" (tuple "idempotency-key" ""))
                        (k  (tuple "idempotency-key" k)))))))
    (case (httpc:request 'post
            (tuple url headers "application/cbcl" body)
            (list (tuple 'timeout 5000))
            (list))
      ((tuple 'ok (tuple (tuple _vsn status _reason) resp-headers resp-body))
       (tuple 'ok status resp-headers resp-body))
      (other (tuple 'error other)))))

(defun alt-auth-header ()
  "Bearer shr_test-key-bob.bob-secret-stable")

(defun header-value (headers name)
  ;; httpc returns headers as a list of {string, string} tuples, lowercased.
  (case (lists:keyfind name 1 headers)
    ('false 'not-found)
    ((tuple _ v) v)))

(defun to-binary (x)
  (cond
    ((is_binary x) x)
    ((is_list x)   (list_to_binary x))
    ('true         (error (tuple 'cannot-convert x)))))
