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
    (record_selection_latency 1)))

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
