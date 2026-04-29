;;;; Effectful shell: observability — structured logs + Prometheus metrics
;;;; (OBS-001..005, NFR-003).
;;;;
;;;; Registers Prometheus counters/histograms at boot. Provides thin record
;;;; functions that the rest of the auth-shell layer calls; these emit a
;;;; structured logger event AND bump the matching metric in one call so
;;;; callers don't have to remember both. Also enforces the never-log
;;;; invariant for sensitive fields (private keys, mnemonic plaintext, K).

(defmodule cbcl-auth-shell-observability
  (export
    (setup 0)
    (record_enrollment 2)
    (record_auth_attempt 2)
    (record_revocation 1)
    (record_mnemonic_event 2)
    (record_key_generated 1)
    (observe_registry_lookup 1)
    (set_registry_gauges 2)
    (sanitise 1)))

;;; -------------------------------------------------------------------------
;;; setup/0 — register all metrics. Idempotent (catches the already-registered
;;; error so re-runs in tests don't fail).
;;; -------------------------------------------------------------------------

(defun setup ()
  ;; Counters
  (declare-counter   #"enrollment_attempts_total"
                     #"Enrollment attempts (labels: outcome, error_code)"
                     '(outcome error_code))
  (declare-counter   #"auth_attempts_total"
                     #"Auth verify attempts (labels: outcome, error_code)"
                     '(outcome error_code))
  (declare-counter   #"revocations_total"
                     #"Agents revoked (labels: actor)"
                     '(actor))
  ;; SPEC-008 OBS-001 + OBS-002 — cbcl-erl parser telemetry. The
  ;; previous design carried a `backend` label to distinguish the LFE
  ;; fallback from the NIF; with the LFE parser removed (REQ-006) the
  ;; cbcl-erl NIF is the only backend, so the label is dropped to keep
  ;; the metric surface honest.
  (declare-counter   #"cbcl_router_parse_total"
                     #"CBCL parse calls by outcome (ok|error)"
                     '(outcome))
  (declare-histogram #"cbcl_router_parse_duration_seconds"
                     #"CBCL parse latency (SPEC-008 NFR-001)"
                     '()
                     '(0.00001 0.00005 0.0001 0.0005 0.001 0.005 0.025 0.1))
  ;; Histograms
  (declare-histogram #"enrollment_duration_ms"
                     #"End-to-end enrollment handshake duration"
                     '()
                     '(50 100 200 400 800 1600))
  (declare-histogram #"auth_verification_duration_ms"
                     #"POST /auth/v1/verify latency"
                     '()
                     '(1 5 10 25 50 100))
  (declare-histogram #"registry_lookup_duration_ms"
                     #"Registry:lookup/1 latency (NFR-003)"
                     '()
                     '(1 5 10 25 50 100))
  ;; Gauges
  (declare-gauge     #"revocation_propagation_latency_ms"
                     #"Time from revoke call to last token rejected"
                     '())
  (declare-gauge     #"registry_active_agents_total"
                     #"Active (non-revoked) registered agents"
                     '())
  (declare-gauge     #"registry_revoked_agents_total"
                     #"Revoked agents still retained for audit"
                     '())
  'ok)

;;; -------------------------------------------------------------------------
;;; Recording helpers
;;; -------------------------------------------------------------------------

(defun record_enrollment (outcome error-code)
  ;; outcome :: started | succeeded | failed
  (logger:info (map 'event 'enrollment 'outcome outcome 'error_code error-code))
  (catch (prometheus_counter:inc #"enrollment_attempts_total"
                                 (list outcome (atom-to-bin error-code))))
  'ok)

(defun record_auth_attempt (outcome error-code)
  ;; outcome :: succeeded | failed
  (logger:info (map 'event 'auth 'outcome outcome 'error_code error-code))
  (catch (prometheus_counter:inc #"auth_attempts_total"
                                 (list outcome (atom-to-bin error-code))))
  'ok)

(defun record_revocation (actor)
  (logger:info (map 'event 'agent_revoked 'actor actor))
  (catch (prometheus_counter:inc #"revocations_total" (list actor)))
  'ok)

;;; OBS-002: mnemonic lifecycle. Mnemonic VALUE must never appear in fields.
(defun record_mnemonic_event (event-name fields)
  (logger:info (maps:put 'event event-name (sanitise fields)))
  'ok)

;;; OBS-001: agent key generation events.
(defun record_key_generated (fields)
  (logger:info (maps:put 'event 'agent_key_generated (sanitise fields)))
  'ok)

(defun observe_registry_lookup (duration-us)
  (catch (prometheus_histogram:observe
           #"registry_lookup_duration_ms" '() (us->ms duration-us)))
  'ok)

(defun set_registry_gauges (active revoked)
  (catch (prometheus_gauge:set #"registry_active_agents_total"  '() active))
  (catch (prometheus_gauge:set #"registry_revoked_agents_total" '() revoked))
  'ok)

;;; -------------------------------------------------------------------------
;;; sanitise/1 — strip sensitive fields before they reach a log line.
;;; The set of forbidden field names is the union of:
;;;   - mnemonic / phrase / word_index_bytes      (OBS-002 invariant)
;;;   - private_key / signing_key / k / session_key (OBS-001 invariant)
;;;   - password / password_bytes                 (defence in depth)
;;; -------------------------------------------------------------------------

(defun sanitise (m)
  (maps:fold
    (lambda (k v acc)
      (case k
        ('mnemonic         (maps:put k #"<redacted>" acc))
        ('phrase           (maps:put k #"<redacted>" acc))
        ('word_index_bytes (maps:put k #"<redacted>" acc))
        ('password         (maps:put k #"<redacted>" acc))
        ('password_bytes   (maps:put k #"<redacted>" acc))
        ('private_key      (maps:put k #"<redacted>" acc))
        ('signing_key      (maps:put k #"<redacted>" acc))
        ('k                (maps:put k #"<redacted>" acc))
        ('session_key      (maps:put k #"<redacted>" acc))
        (_                 (maps:put k v acc))))
    (maps:new)
    m))

;;; -------------------------------------------------------------------------
;;; Internals — wrappers that swallow already_registered so setup/0 is safe
;;; to call repeatedly (eunit etc).
;;; -------------------------------------------------------------------------

(defun declare-counter (name help labels)
  (catch (prometheus_counter:declare
           (list (tuple 'name name) (tuple 'help help) (tuple 'labels labels))))
  'ok)

(defun declare-histogram (name help labels buckets)
  (catch (prometheus_histogram:declare
           (list (tuple 'name name) (tuple 'help help)
                 (tuple 'labels labels) (tuple 'buckets buckets))))
  'ok)

(defun declare-gauge (name help labels)
  (catch (prometheus_gauge:declare
           (list (tuple 'name name) (tuple 'help help) (tuple 'labels labels))))
  'ok)

(defun us->ms (us) (/ us 1000))

(defun atom-to-bin (a)
  (cond
    ((is_atom a)   (erlang:atom_to_binary a 'utf8))
    ((is_binary a) a)
    ('true         (erlang:list_to_binary (io_lib:format "~p" (list a))))))
