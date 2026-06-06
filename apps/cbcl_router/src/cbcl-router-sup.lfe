;;;; Top-level supervisor for cbcl-router.
;;;;
;;;; Strategy: one_for_one — crashes in one worker don't take down
;;;; the others. This is adequate because the dispatcher, agent
;;;; registry, and storage each hold independent state.
;;;;
;;;; For SPEC-001 REQ-011 supervision policies per capability
;;;; (fail_stop, redispatch), a per-capability sub-supervisor will
;;;; live under cbcl-dispatcher. See TODO in that module.

(defmodule cbcl-router-sup
  (behaviour supervisor)
  (export
    (start_link 0)
    (init 1)))

(defun start_link ()
  (supervisor:start_link
    (tuple 'local 'cbcl-router-sup)
    (MODULE)
    '()))

(defun init (_args)
  (let ((sup-flags (map 'strategy 'one_for_one
                        'intensity 5
                        'period   10))
        (children
          (list
            ;; Server-secret: loads or generates server_secret, derives
            ;; k_mnemonic and k_audit, then scrubs the raw secret (REQ-014).
            ;; Must start first — downstream components depend on subkeys.
            (map 'id       'cbcl-auth-shell-server-secret
                 'start    (tuple 'cbcl-auth-shell-server-secret 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-server-secret))

            ;; Router keypair: Ed25519 keypair persisted as seed (REQ-015).
            ;; Independent of server-secret; must start early so enrollment
            ;; can include router_public_key in EnrollmentAck.
            (map 'id       'cbcl-auth-shell-router-keypair
                 'start    (tuple 'cbcl-auth-shell-router-keypair 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-router-keypair))

            ;; Audit log: durable HMAC-chained append-only log (REQ-012).
            ;; Depends on server-secret for k_audit; must start after it.
            (map 'id       'cbcl-auth-shell-audit-log
                 'start    (tuple 'cbcl-auth-shell-audit-log 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-audit-log))

            ;; Rate limiter: sliding-window ETS counters (NFR-005).
            (map 'id       'cbcl-auth-shell-rate-limiter
                 'start    (tuple 'cbcl-auth-shell-rate-limiter 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-rate-limiter))

            ;; Challenge store: ETS-backed single-use nonces (CON-005; REQ-008).
            (map 'id       'cbcl-auth-shell-challenge-store
                 'start    (tuple 'cbcl-auth-shell-challenge-store 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-challenge-store))

            ;; Session token: EdDSA JWT issuer/verifier with ETS revocation list
            ;; (NFR-007, CON-006; REQ-010a). Depends on router-keypair for signing.
            (map 'id       'cbcl-auth-shell-session-token
                 'start    (tuple 'cbcl-auth-shell-session-token 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-session-token))

            ;; Auth-shell registry: Mnesia + ETS cache, stores public keys (CON-004; REQ-007).
            (map 'id       'cbcl-auth-shell-registry
                 'start    (tuple 'cbcl-auth-shell-registry 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-registry))

            ;; Mnemonic store: Mnesia-backed enrollment phrase HMAC table (CON-002; REQ-002..004).
            (map 'id       'cbcl-auth-shell-mnemonic-store
                 'start    (tuple 'cbcl-auth-shell-mnemonic-store 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-auth-shell-mnemonic-store))

            ;; Connected-agent registry: ETS-backed, tracks capabilities.
            (map 'id       'cbcl-agent-registry
                 'start    (tuple 'cbcl-agent-registry 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-agent-registry))

            ;; Receipt-log storage (ETS stub; Mnesia later).
            (map 'id       'cbcl-storage
                 'start    (tuple 'cbcl-storage 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-storage))

            ;; Dialect store: content-addressed registry of CBCL
            ;; dialects published by agents (SPEC-009).
            (map 'id       'cbcl-dialect-store
                 'start    (tuple 'cbcl-dialect-store 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-dialect-store))

            ;; Subscription store: tracks agents subscribed to dialect
            ;; announcements (SPEC-009 slice 2).
            (map 'id       'cbcl-subscription-store
                 'start    (tuple 'cbcl-subscription-store 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-subscription-store))

            ;; Dispatcher: receives asks, selects an agent, forwards.
            (map 'id       'cbcl-dispatcher
                 'start    (tuple 'cbcl-dispatcher 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-dispatcher))

            ;; SPEC-012 REQ-006: single-use nonce store for HTTP-ingress replay
            ;; defence.
            (map 'id       'cbcl-nonce-store
                 'start    (tuple 'cbcl-nonce-store 'start_link (list))
                 'restart  'permanent
                 'shutdown 5000
                 'type     'worker
                 'modules  (list 'cbcl-nonce-store)))))
    (tuple 'ok (tuple sup-flags children))))
