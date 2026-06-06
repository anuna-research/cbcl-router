;;;; cbcl-wire-obs: signed-member wire observability (SPEC-012 OBS-001).
;;;;
;;;; Per-frame signature-verify count + failure rate, and a verify-duration
;;;; histogram backing NFR-001 (p95 <= 1ms). Emitted from the handler seam
;;;; (cbcl-agent-ws), never the pure crypto_core. All prometheus calls are
;;;; catch-wrapped so telemetry can never crash the verify hot path; setup/0 is
;;;; idempotent (safe to call repeatedly under eunit).

(defmodule cbcl-wire-obs
  (export
    (setup 0)
    (record_verify 2)
    (record_selection_latency 1)
    (record_lease_failover 0)
    (record_exactly_once_violation 0)
    (record_ingress_rejection 1)))

(defun VIOLATIONS () #"cbcl_router_exactly_once_violations_total")
(defun FAILOVERS ()  #"cbcl_router_lease_cap_failover_total")
(defun INGRESS-REJECT () #"cbcl_router_ingress_rejections_total")

(defun COUNTER () #"cbcl_router_frame_verify_total")
(defun HISTO ()   #"cbcl_router_frame_verify_duration_seconds")
(defun SEL-HISTO () #"cbcl_router_selection_duration_seconds")

;; Buckets centred on the sub-millisecond NFR-001 budget.
(defun BUCKETS () (list 0.0001 0.00025 0.0005 0.001 0.0025 0.005 0.01 0.05))
;; Routing selection buckets span the 50ms NFR-002 budget.
(defun SEL-BUCKETS () (list 0.0001 0.0005 0.001 0.005 0.01 0.025 0.05 0.1))

(defun setup ()
  (catch (prometheus_counter:declare
           (list (tuple 'name (COUNTER))
                 (tuple 'help #"Per-frame signed-member signature verifications by outcome")
                 (tuple 'labels (list 'outcome)))))
  (catch (prometheus_histogram:declare
           (list (tuple 'name (HISTO))
                 (tuple 'help #"Per-frame signature verify duration (seconds)")
                 (tuple 'labels '())
                 (tuple 'buckets (BUCKETS)))))
  (catch (prometheus_histogram:declare
           (list (tuple 'name (SEL-HISTO))
                 (tuple 'help #"Routing-hub agent-selection duration (seconds)")
                 (tuple 'labels '())
                 (tuple 'buckets (SEL-BUCKETS)))))
  ;; OBS-002: routed-ask exactly-once acceptance violations — should stay 0;
  ;; and lease-cap forced failovers (a rise signals lease mis-tuning).
  (catch (prometheus_counter:declare
           (list (tuple 'name (VIOLATIONS))
                 (tuple 'help #"Routed-ask exactly-once acceptance violations (should be 0)")
                 (tuple 'labels '()))))
  (catch (prometheus_counter:declare
           (list (tuple 'name (FAILOVERS))
                 (tuple 'help #"Lease-cap forced failovers (redispatch exhausted)")
                 (tuple 'labels '()))))
  ;; OBS-004: HTTP-ingress rejections by kind (auth-reject, nonce-replay,
  ;; missing-nonce, rate-limited).
  (catch (prometheus_counter:declare
           (list (tuple 'name (INGRESS-REJECT))
                 (tuple 'help #"HTTP-ingress rejections by kind")
                 (tuple 'labels (list 'kind)))))
  'ok)

;; record_verify(Outcome :: 'ok | 'fail, DurationMicroseconds :: integer())
(defun record_verify (outcome us)
  (catch (prometheus_counter:inc (COUNTER) (list outcome)))
  (catch (prometheus_histogram:observe (HISTO) '() (/ us 1000000.0)))
  'ok)

;; OBS-003 / NFR-002: routing selection latency (microseconds -> seconds).
(defun record_selection_latency (us)
  (catch (prometheus_histogram:observe (SEL-HISTO) '() (/ us 1000000.0)))
  'ok)

;; OBS-002: a lease reached the redispatch cap and was failed over.
(defun record_lease_failover ()
  (catch (prometheus_counter:inc (FAILOVERS)))
  'ok)

;; OBS-002: a routed-ask exactly-once violation was detected (target: never).
(defun record_exactly_once_violation ()
  (catch (prometheus_counter:inc (VIOLATIONS)))
  'ok)

;; OBS-004: an HTTP-ingress request was rejected. Kind :: 'auth-reject |
;; 'nonce-replay | 'missing-nonce | 'rate-limited.
(defun record_ingress_rejection (kind)
  (catch (prometheus_counter:inc (INGRESS-REJECT) (list kind)))
  'ok)
