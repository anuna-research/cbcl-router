;;;; Audit-log unit tests (TEST-060..064).
;;;;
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
