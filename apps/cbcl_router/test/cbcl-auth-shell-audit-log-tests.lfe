;;;; Audit-log unit tests (TEST-044..046, TEST-060..064).
;;;;
;;;; TEST-044: HMAC chain integrity — 5 entries, tamper entry 3 (seq 2)
;;;; TEST-045: Completeness — all required event types round-trip correctly
;;;; TEST-046: Crash durability — no torn-write entry after simulated SIGKILL
;;;; TEST-060: append/2 returns {ok, 32-byte MAC}
;;;; TEST-061: read/1 returns entries with correct seq, event_type, and fields
;;;; TEST-062: verify_chain/0 returns {ok, LastMAC} for an intact log
;;;; TEST-063: verify_chain/0 detects a tampered first entry
;;;; TEST-064: verify_chain/0 detects a tampered mid-chain entry at correct seq

(defmodule cbcl-auth-shell-audit-log-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;;; -----------------------------------------------------------------------
;;; Helpers
;;; -----------------------------------------------------------------------

(defun ensure-started ()
  (case (erlang:whereis 'cbcl-auth-shell-server-secret)
    ('undefined (cbcl-auth-shell-server-secret:start_link))
    (_ 'ok))
  (case (erlang:whereis 'cbcl-auth-shell-audit-log)
    ('undefined (cbcl-auth-shell-audit-log:start_link))
    (_ 'ok)))

(defun fresh ()
  (ensure-started)
  (cbcl-auth-shell-audit-log:flush))

(defun temp-log-path ()
  (lists:flatten
    (io_lib:format "/tmp/cbcl-audit-test-~w.bin"
                   (list (erlang:unique_integer '(positive))))))

(defun stop-audit-log ()
  (case (erlang:whereis 'cbcl-auth-shell-audit-log)
    ('undefined 'ok)
    (pid (gen_server:stop pid))))

;;; -----------------------------------------------------------------------
;;; TEST-060: append returns {ok, 32-byte MAC}
;;; -----------------------------------------------------------------------

(deftest test-060-append-returns-mac
  (fresh)
  (let ((result (cbcl-auth-shell-audit-log:append 'test_event (map 'x 1))))
    (is-equal 'ok (element 1 result))
    (is-equal 32 (byte_size (element 2 result)))))

;;; -----------------------------------------------------------------------
;;; TEST-061: read returns entries with correct fields
;;; -----------------------------------------------------------------------

(deftest test-061-read-returns-entries
  (fresh)
  (cbcl-auth-shell-audit-log:append 'enroll (map 'agent_id #"a1"))
  (cbcl-auth-shell-audit-log:append 'revoke (map 'agent_id #"a2"))
  (let* ((result  (cbcl-auth-shell-audit-log:read 10))
         (entries (element 2 result)))
    (is-equal 'ok (element 1 result))
    (is-equal 2 (length entries))
    (let ((e0 (lists:nth 1 entries))
          (e1 (lists:nth 2 entries)))
      ;; Sequence numbers are 0 and 1
      (is-equal 0 (maps:get 'seq e0))
      (is-equal 1 (maps:get 'seq e1))
      ;; Event types round-trip correctly
      (is-equal 'enroll (maps:get 'event_type e0))
      (is-equal 'revoke (maps:get 'event_type e1))
      ;; Each entry carries a 32-byte MAC
      (is-equal 32 (byte_size (maps:get 'mac e0)))
      (is-equal 32 (byte_size (maps:get 'mac e1))))))

;;; -----------------------------------------------------------------------
;;; TEST-062: verify_chain returns {ok, LastMAC} for an intact log
;;; -----------------------------------------------------------------------

(deftest test-062-verify-chain-intact-log
  (fresh)
  (cbcl-auth-shell-audit-log:append 'event_a (map))
  (let (((tuple 'ok last-mac) (cbcl-auth-shell-audit-log:append 'event_b (map))))
    (let ((result (cbcl-auth-shell-audit-log:verify_chain)))
      (is-equal 'ok (element 1 result))
      (is-equal last-mac (element 2 result)))))

;;; -----------------------------------------------------------------------
;;; TEST-063: verify_chain detects a tampered first entry
;;; -----------------------------------------------------------------------

(deftest test-063-verify-chain-detects-first-entry-tamper
  (let ((path (temp-log-path)))
    (stop-audit-log)
    (application:set_env 'cbcl_router 'audit_log_path path)
    (cbcl-auth-shell-audit-log:start_link)
    (cbcl-auth-shell-audit-log:append 'event_a (map 'k 1))
    (cbcl-auth-shell-audit-log:append 'event_b (map 'k 2))
    (stop-audit-log)
    ;; Flip a byte inside the first entry's payload
    (let* (((tuple 'ok data) (file:read_file path))
           (flip-offset 10)
           (orig-byte   (binary:at data flip-offset))
           (bad-byte    (bxor orig-byte 255))
           (patched     (erlang:iolist_to_binary
                          (list (binary:part data 0 flip-offset)
                                (list bad-byte)
                                (binary:part data (+ flip-offset 1)
                                             (- (byte_size data) flip-offset 1))))))
      (file:write_file path patched))
    ;; Restart with the same (tampered) path
    (cbcl-auth-shell-audit-log:start_link)
    (let ((result (cbcl-auth-shell-audit-log:verify_chain)))
      (is-equal 'error (element 1 result))
      (is-equal 'tamper_at (element 1 (element 2 result)))
      (is-equal 0 (element 2 (element 2 result))))
    ;; Cleanup
    (stop-audit-log)
    (file:delete path)
    (application:unset_env 'cbcl_router 'audit_log_path)))

;;; -----------------------------------------------------------------------
;;; TEST-064: verify_chain reports the correct seq for a mid-chain tamper
;;; -----------------------------------------------------------------------

(deftest test-064-verify-chain-reports-correct-seq-for-mid-tamper
  (let ((path (temp-log-path)))
    (stop-audit-log)
    (application:set_env 'cbcl_router 'audit_log_path path)
    (cbcl-auth-shell-audit-log:start_link)
    (cbcl-auth-shell-audit-log:append 'event_a (map 'k 1))
    (cbcl-auth-shell-audit-log:append 'event_b (map 'k 2))
    (cbcl-auth-shell-audit-log:append 'event_c (map 'k 3))
    (stop-audit-log)
    ;; Read the raw log and find the start of the second record.
    ;; Record 0 occupies bytes [0 .. 4+entry0len+32-1].
    ;; Flip a byte inside record 1's entry bytes.
    (let* (((tuple 'ok data) (file:read_file path))
           (r0-entry-len  (binary:decode_unsigned (binary:part data 0 4) 'big))
           (r0-size       (+ 4 r0-entry-len 32))
           ;; Tamper byte is inside record 1's entry (skip 4-byte length prefix)
           (flip-offset   (+ r0-size 4 5))
           (orig-byte     (binary:at data flip-offset))
           (bad-byte      (bxor orig-byte 255))
           (patched       (erlang:iolist_to_binary
                            (list (binary:part data 0 flip-offset)
                                  (list bad-byte)
                                  (binary:part data (+ flip-offset 1)
                                               (- (byte_size data) flip-offset 1))))))
      (file:write_file path patched))
    (cbcl-auth-shell-audit-log:start_link)
    (let ((result (cbcl-auth-shell-audit-log:verify_chain)))
      (is-equal 'error (element 1 result))
      (is-equal (tuple 'tamper_at 1) (element 2 result)))
    ;; Cleanup
    (stop-audit-log)
    (file:delete path)
    (application:unset_env 'cbcl_router 'audit_log_path)))

;;; -----------------------------------------------------------------------
;;; TEST-044: HMAC chain integrity — 5 entries, tamper entry 3 (seq 2)
;;; -----------------------------------------------------------------------

(deftest test-044-hmac-chain-integrity-five-entries
  (let ((path (temp-log-path)))
    (ensure-started)
    (stop-audit-log)
    (application:set_env 'cbcl_router 'audit_log_path path)
    (cbcl-auth-shell-audit-log:start_link)
    (cbcl-auth-shell-audit-log:append 'event_0 (map 'k 0))
    (cbcl-auth-shell-audit-log:append 'event_1 (map 'k 1))
    (cbcl-auth-shell-audit-log:append 'event_2 (map 'k 2))
    (cbcl-auth-shell-audit-log:append 'event_3 (map 'k 3))
    (cbcl-auth-shell-audit-log:append 'event_4 (map 'k 4))
    (stop-audit-log)
    ;; Tamper entry 3 (seq=2, 0-indexed): flip a byte inside its entry_bytes.
    ;; Navigate past record 0 and record 1 to reach record 2's payload region.
    (let* (((tuple 'ok data) (file:read_file path))
           (r0-elen  (binary:decode_unsigned (binary:part data 0 4) 'big))
           (r0-size  (+ 4 r0-elen 32))
           (r1-elen  (binary:decode_unsigned (binary:part data r0-size 4) 'big))
           (r1-size  (+ 4 r1-elen 32))
           (r2-start (+ r0-size r1-size))
           ;; Byte 5 inside record 2's entry_bytes (skip 4-byte length prefix)
           (flip-off (+ r2-start 4 5))
           (orig     (binary:at data flip-off))
           (bad      (bxor orig 255))
           (patched  (erlang:iolist_to_binary
                       (list (binary:part data 0 flip-off)
                             (list bad)
                             (binary:part data (+ flip-off 1)
                                          (- (byte_size data) flip-off 1))))))
      (file:write_file path patched))
    (cbcl-auth-shell-audit-log:start_link)
    ;; verify_chain detects tampering at seq 2 (entry 3, 1-indexed)
    (let ((result (cbcl-auth-shell-audit-log:verify_chain)))
      (is-equal 'error (element 1 result))
      (is-equal (tuple 'tamper_at 2) (element 2 result)))
    ;; Cleanup
    (stop-audit-log)
    (file:delete path)
    (application:unset_env 'cbcl_router 'audit_log_path)))

;;; -----------------------------------------------------------------------
;;; TEST-045: Completeness — all required event types round-trip correctly
;;; -----------------------------------------------------------------------

(deftest test-045-completeness-all-event-types
  (fresh)
  (cbcl-auth-shell-audit-log:append 'enrollment
    (map 'agent_id #"agent-045" 'actor #"system" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'auth_success
    (map 'agent_id #"agent-045" 'actor #"agent-045" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'auth_failure
    (map 'agent_id #"agent-045" 'actor #"agent-045" 'outcome 'fail))
  (cbcl-auth-shell-audit-log:append 'revocation
    (map 'agent_id #"agent-045" 'actor #"admin" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'rotation
    (map 'agent_id #"agent-045" 'actor #"agent-045" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'bootstrap_admin_registration
    (map 'agent_id #"bootstrap-admin" 'actor #"system" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'issue_mnemonic
    (map 'agent_id #"agent-045" 'actor #"admin" 'outcome 'ok))
  (cbcl-auth-shell-audit-log:append 'bootstrap_admin_revoke_rejected
    (map 'agent_id #"bootstrap-admin" 'actor #"admin" 'outcome 'rejected))
  (let* ((result  (cbcl-auth-shell-audit-log:read 20))
         (entries (element 2 result)))
    (is-equal 'ok (element 1 result))
    (is-equal 8 (length entries))
    ;; All event types appear in order
    (is-equal (list 'enrollment 'auth_success 'auth_failure
                    'revocation 'rotation 'bootstrap_admin_registration
                    'issue_mnemonic 'bootstrap_admin_revoke_rejected)
              (lists:map (lambda (e) (maps:get 'event_type e)) entries))
    ;; Every entry has a 32-byte MAC and a positive timestamp
    (is (lists:all
          (lambda (e)
            (andalso (=:= 32 (byte_size (maps:get 'mac e)))
                     (> (maps:get 'timestamp e) 0)))
          entries))
    ;; Fields round-trip for the enrollment entry
    (let ((fields (maps:get 'fields (lists:nth 1 entries))))
      (is-equal #"agent-045" (proplists:get_value 'agent_id fields))
      (is-equal #"system"    (proplists:get_value 'actor fields))
      (is-equal 'ok          (proplists:get_value 'outcome fields)))))

;;; -----------------------------------------------------------------------
;;; TEST-046: Crash durability — no torn-write entry after simulated SIGKILL
;;; -----------------------------------------------------------------------

(deftest test-046-crash-durability-no-torn-write
  (let ((path (temp-log-path)))
    (ensure-started)
    (stop-audit-log)
    (application:set_env 'cbcl_router 'audit_log_path path)
    (cbcl-auth-shell-audit-log:start_link)
    ;; Append 3 entries; each is fsync'd before returning
    (cbcl-auth-shell-audit-log:append 'enrollment   (map 'agent_id #"agent-16"))
    (cbcl-auth-shell-audit-log:append 'auth_success (map 'agent_id #"agent-16"))
    (cbcl-auth-shell-audit-log:append 'revocation   (map 'agent_id #"agent-16"))
    (stop-audit-log)
    ;; Simulate a torn write: append a 4-byte length-only prefix that claims a
    ;; 200-byte entry but provides no payload or MAC — exactly what a SIGKILL
    ;; mid-write leaves behind.
    (let* (((tuple 'ok data) (file:read_file path))
           (torn (erlang:iolist_to_binary (list data (list 0 0 0 200)))))
      (file:write_file path torn))
    ;; Restart with the torn file — init must detect and truncate the partial record
    (cbcl-auth-shell-audit-log:start_link)
    ;; The 3 committed entries must still be present; the torn write is gone
    (let* ((result  (cbcl-auth-shell-audit-log:read 10))
           (entries (element 2 result)))
      (is-equal 'ok (element 1 result))
      (is-equal 3 (length entries))
      (is-equal 'enrollment   (maps:get 'event_type (lists:nth 1 entries)))
      (is-equal 'auth_success (maps:get 'event_type (lists:nth 2 entries)))
      (is-equal 'revocation   (maps:get 'event_type (lists:nth 3 entries))))
    ;; HMAC chain verifies from genesis with no torn-write entry in it
    (is-equal 'ok (element 1 (cbcl-auth-shell-audit-log:verify_chain)))
    ;; New appends succeed and extend the chain from the recovery point
    (let ((result (cbcl-auth-shell-audit-log:append 'rotation (map 'agent_id #"agent-16"))))
      (is-equal 'ok (element 1 result))
      (is-equal 32 (byte_size (element 2 result))))
    ;; The new entry is readable after recovery
    (let* ((result  (cbcl-auth-shell-audit-log:read 10))
           (entries (element 2 result)))
      (is-equal 4 (length entries))
      (is-equal 'rotation (maps:get 'event_type (lists:nth 4 entries))))
    ;; Cleanup
    (stop-audit-log)
    (file:delete path)
    (application:unset_env 'cbcl_router 'audit_log_path)))
