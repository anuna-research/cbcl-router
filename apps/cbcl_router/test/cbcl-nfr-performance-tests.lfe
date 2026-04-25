;;;; NFR performance benchmarks (TEST-060..062).
;;;;
;;;; These run as standard ltest cases and emit a summary line so CI can
;;;; surface regressions. The thresholds are deliberately conservative so
;;;; the suite doesn't flake on shared CI workers; the production hardware
;;;; targets in the spec are the real gate (documented in the test README).
;;;;
;;;;   TEST-060  auth_verification_duration_ms p99 ≤ 20 ms (handlers spec)
;;;;             this suite checks Ed25519 verify p99 ≤ 5 ms which is the
;;;;             dominant cost in the verify path
;;;;   TEST-061  SPAKE2 handshake p99 ≤ 150 ms (NFR-002, loopback)
;;;;             we measure init-initiator + step0 + step1 + step2 round-
;;;;             trip on the same process — pure crypto, no I/O
;;;;   TEST-062  registry:lookup p99 ≤ 10 ms with 1k entries
;;;;             a 100k-entry test exists separately as a manual run

(defmodule cbcl-nfr-performance-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Setup
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (lists:foreach
    (lambda (mod)
      (case (erlang:whereis mod)
        ('undefined (apply mod 'start_link '()))
        (_ 'ok)))
    '(cbcl-auth-shell-server-secret
      cbcl-auth-shell-router-keypair
      cbcl-auth-shell-registry)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-registry:flush))

;;; -----------------------------------------------------------------------
;;; Latency measurement helpers
;;; -----------------------------------------------------------------------

(defun time-us (thunk)
  (let* ((t0 (erlang:monotonic_time 'microsecond))
         (_  (funcall thunk))
         (t1 (erlang:monotonic_time 'microsecond)))
    (- t1 t0)))

(defun samples (n thunk)
  (lists:map (lambda (_) (time-us thunk)) (lists:seq 1 n)))

(defun p99 (latencies)
  (let* ((sorted (lists:sort latencies))
         (n      (length sorted))
         (idx    (max 1 (round (* n 0.99)))))
    (lists:nth idx sorted)))

(defun us-to-ms (us) (/ us 1000.0))

;;; -----------------------------------------------------------------------
;;; TEST-060: Ed25519 verify p99 ≤ 5 ms (200-sample budget)
;;; -----------------------------------------------------------------------

(deftest test-060-ed25519-verify-latency
  (let* ((`#(,pk ,sk) (cbcl-crypto-ed25519:keygen (crypto:strong_rand_bytes 32)))
         (msg #"perf-test-message")
         (sig (cbcl-crypto-ed25519:sign sk msg))
         (latencies (samples 200
                      (lambda () (cbcl-crypto-ed25519:verify pk msg sig))))
         (p99-us  (p99 latencies))
         (p99-ms  (us-to-ms p99-us)))
    (io:format "~n  TEST-060 ed25519:verify p99=~p ms (target ≤ 5)~n"
               (list p99-ms))
    (is (=< p99-ms 5.0))))

;;; -----------------------------------------------------------------------
;;; TEST-061: SPAKE2 full handshake p99 ≤ 150 ms (50-sample budget)
;;; -----------------------------------------------------------------------

(defun spake2-roundtrip-thunk ()
  (lambda ()
    (let* ((init-pw  (map 'password_bytes  (binary:copy #"\x42" 5)
                          'agent_id        #"perf-agent"
                          'deployment_id   #"perf-dep"
                          'ephemeral       (crypto:strong_rand_bytes 64)))
           (resp-pw  (map 'password_bytes  (binary:copy #"\x42" 5)
                          'agent_id        #"perf-agent"
                          'deployment_id   #"perf-dep"
                          'ephemeral       (crypto:strong_rand_bytes 64)))
           (s-i      (cbcl-crypto-spake2:init-initiator init-pw))
           (s-r      (cbcl-crypto-spake2:init-responder resp-pw))
           (`#(ok ,msg-a ,s-i1) (cbcl-crypto-spake2:step s-i  #""))
           (`#(ok ,msg-b ,s-r1) (cbcl-crypto-spake2:step s-r  msg-a))
           (`#(ok ,mac-a ,s-i2) (cbcl-crypto-spake2:step s-i1 msg-b))
           (`#(ok ,_mac-b ,s-r2) (cbcl-crypto-spake2:step s-r1 mac-a)))
      (cbcl-crypto-spake2:step s-i2 _mac-b)
      (cbcl-crypto-spake2:step s-r2 #""))))

(deftest test-061-spake2-handshake-latency
  (let* ((latencies (samples 50 (spake2-roundtrip-thunk)))
         (p99-us    (p99 latencies))
         (p99-ms    (us-to-ms p99-us)))
    (io:format "~n  TEST-061 spake2 handshake p99=~p ms (target ≤ 150)~n"
               (list p99-ms))
    (is (=< p99-ms 150.0))))

;;; -----------------------------------------------------------------------
;;; TEST-062: registry:lookup p99 ≤ 10 ms with 1 000 entries
;;; A 100k-entry version exists in the manual benchmark suite; running it
;;; in normal CI is too slow.
;;; -----------------------------------------------------------------------

(deftest test-062-registry-lookup-latency
  (fresh)
  (let* ((n 1000)
         ;; Pre-load the registry.
         (_  (lists:foreach
               (lambda (i)
                 (let* ((id (erlang:list_to_binary
                              (io_lib:format "agent-~p" (list i))))
                        (`#(,pk ,_) (cbcl-crypto-ed25519:keygen
                                      (crypto:strong_rand_bytes 32))))
                   (cbcl-auth-shell-registry:register id pk (map))))
               (lists:seq 1 n)))
         (probe-id (erlang:list_to_binary
                     (io_lib:format "agent-~p" (list (rand:uniform n)))))
         (latencies (samples 200
                      (lambda () (cbcl-auth-shell-registry:lookup probe-id))))
         (p99-us  (p99 latencies))
         (p99-ms  (us-to-ms p99-us)))
    (io:format "~n  TEST-062 registry:lookup p99=~p ms (target ≤ 10)~n"
               (list p99-ms))
    (is (=< p99-ms 10.0))))
