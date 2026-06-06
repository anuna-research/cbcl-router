;;;; Tests for cbcl-wire-obs — OBS-001 per-frame verify metrics. Drives the real
;;;; handler seam (cbcl-agent-ws:verify-frame) and asserts the prometheus counter
;;;; advances by outcome. `rebar3 eunit` (needs prometheus + enacl).

(defmodule cbcl-wire-obs-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun verify-count (outcome)
  (case (catch (prometheus_counter:value #"cbcl_router_frame_verify_total"
                                         (list outcome)))
    (n (when (is_number n)) n)
    (_ 0)))

(deftest test-records-verify-outcomes-by-label
  (application:ensure_all_started 'prometheus)
  (cbcl-wire-obs:setup)
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (binary:copy (binary 3) 32)))
         (ctx     (cbcl-agent-ws:new-conn-ctx #"hub" #"nonce" pk))
         (payload #"(ask @bob \"go\")")
         (env     (cbcl-signed-frame:envelope
                    (cbcl-frame-verify:ds-tag) #"hub" #"bob" 1 #"nonce" payload))
         (good    (cbcl-signed-frame:encode 1 payload (cbcl-crypto-ed25519:sign sk env)))
         (bad     (cbcl-signed-frame:encode 1 payload (binary:copy (binary 0) 64)))
         (ok0     (verify-count 'ok))
         (fail0   (verify-count 'fail)))
    ;; a genuine frame increments the ok counter
    (cbcl-agent-ws:verify-frame ctx good)
    ;; a forged (zero-sig) frame increments the fail counter
    (cbcl-agent-ws:verify-frame ctx bad)
    (is (> (verify-count 'ok)   ok0))
    (is (> (verify-count 'fail) fail0))))

(defun histo-count (name)
  (case (catch (prometheus_histogram:value name '()))
    ((tuple buckets _sum) (lists:sum buckets))
    (_ 0)))

;; OBS-003: a dispatch records a selection-latency observation
(deftest test-records-selection-latency
  (application:ensure_all_started 'prometheus)
  (cbcl-wire-obs:setup)
  (let ((before (histo-count #"cbcl_router_selection_duration_seconds")))
    (cbcl-wire-obs:record_selection_latency 1234)
    (is (> (histo-count #"cbcl_router_selection_duration_seconds") before))))

(defun ctr (name)
  (case (catch (prometheus_counter:value name))
    (n (when (is_number n)) n)
    (_ 0)))

;; OBS-002: the exactly-once-violation counter exists and stays 0; lease-cap
;; failovers are counted.
(deftest test-obs-002-counters
  (application:ensure_all_started 'prometheus)
  (cbcl-wire-obs:setup)
  (is-equal 0 (ctr #"cbcl_router_exactly_once_violations_total"))
  (let ((before (ctr #"cbcl_router_lease_cap_failover_total")))
    (cbcl-wire-obs:record_lease_failover)
    (is (> (ctr #"cbcl_router_lease_cap_failover_total") before))))

(defun ctr-l (name labels)
  (case (catch (prometheus_counter:value name labels))
    (n (when (is_number n)) n)
    (_ 0)))

;; OBS-004: HTTP-ingress rejections are counted by kind
(deftest test-obs-004-ingress-rejections
  (application:ensure_all_started 'prometheus)
  (cbcl-wire-obs:setup)
  (let ((before (ctr-l #"cbcl_router_ingress_rejections_total" (list 'rate-limited))))
    (cbcl-wire-obs:record_ingress_rejection 'rate-limited)
    (is (> (ctr-l #"cbcl_router_ingress_rejections_total" (list 'rate-limited)) before))))
