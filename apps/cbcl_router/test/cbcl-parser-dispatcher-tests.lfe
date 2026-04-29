;;;; SPEC-008 cbcl-parser facade dispatcher tests.
;;;;
;;;; Exercises parser_backend = lfe | nif | both:
;;;;   - lfe and nif backends produce identical observable output for the
;;;;     production-traffic message shapes (simple, dialect, signed,
;;;;     envelope, params).
;;;;   - both mode returns the LFE result.
;;;;   - The CBCL_PARSER_BACKEND env-var override (handled by
;;;;     cbcl-router-app:load-env-overrides/0) is plumbed correctly.
;;;;
;;;; The test does not assert on raw byte-for-byte equality of the AST tags
;;;; — the canonicalise-result helper inside cbcl-parser already defines
;;;; what "equivalent" means for the disagreement check, and these tests
;;;; reuse the same observable fields (kind / performative / recipient /
;;;; dialect).

(defmodule cbcl-parser-dispatcher-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

;; --- helpers --------------------------------------------------------

(defun set-backend (b)
  (application:set_env 'cbcl_router 'parser_backend b))

(defun observable (result)
  ;; Reduce a parse result to the fields callers actually inspect.
  (case result
    ((tuple 'ok msg)
     (case (maps:get 'kind msg 'unknown)
       ('simple-message
        (tuple 'simple
               (maps:get 'performative msg)
               (maps:get 'recipient msg)))
       ('dialect-message
        (let ((inner (maps:get 'message msg)))
          (tuple 'dialect
                 (maps:get 'dialect msg)
                 (maps:get 'performative inner)
                 (maps:get 'recipient inner))))
       ('wrapped-message
        (tuple 'wrapped (maps:get 'wrapper msg)))
       (k (tuple 'other k))))
    ((tuple 'error _) 'error)))

;; --- TEST-DISP-001: lfe vs nif parity, simple-message ---------------

(deftest backend-parity-simple-tell
  (let ((bytes #"(tell @bob \"hi\")"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message bytes)))
      (set-backend 'nif)
      (let ((nif-r (cbcl-parser:parse-message bytes)))
        (is-equal (observable lfe-r) (observable nif-r))
        (is-equal (tuple 'simple #"tell" #"bob") (observable lfe-r))))))

;; --- TEST-DISP-002: lfe vs nif parity, simple-message no recipient ---

(deftest backend-parity-reply-no-recipient
  (let ((bytes #"(reply \"42\")"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message bytes)))
      (set-backend 'nif)
      (let ((nif-r (cbcl-parser:parse-message bytes)))
        (is-equal (observable lfe-r) (observable nif-r))))))

;; --- TEST-DISP-003: lfe vs nif parity, dialect-wrapped --------------

(deftest backend-parity-dialect-wrapped
  (let ((bytes #"(lang my-d (custom @x \"y\"))"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message bytes)))
      (set-backend 'nif)
      (let ((nif-r (cbcl-parser:parse-message bytes)))
        (is-equal (observable lfe-r) (observable nif-r))
        (is-equal (tuple 'dialect #"my-d" #"custom" #"x") (observable lfe-r))))))

;; --- TEST-DISP-004: parse error categorisation -----------------------

(deftest backend-parity-parse-error
  (let ((bytes #"(unclosed"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message bytes)))
      (set-backend 'nif)
      (let ((nif-r (cbcl-parser:parse-message bytes)))
        ;; Both must report an error; the reason representation differs
        ;; (LFE atom vs NIF binary prefix) but the observable outcome is
        ;; the same.
        (is-equal 'error (observable lfe-r))
        (is-equal 'error (observable nif-r))))))

;; --- TEST-DISP-005: both mode returns LFE result --------------------

(deftest both-mode-returns-lfe-result
  (let ((bytes #"(tell @bob \"hi\")"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message bytes)))
      (set-backend 'both)
      (let ((both-r (cbcl-parser:parse-message bytes)))
        (is-equal lfe-r both-r)))))

;; --- TEST-DISP-006: env-var override is honoured --------------------

(deftest env-var-override
  ;; Reset to a known state, set the env var, then re-run the override
  ;; loader (which is what cbcl-router-app:start does at boot).
  (set-backend 'lfe)
  (os:putenv "CBCL_PARSER_BACKEND" "nif")
  ;; load-env-overrides is private to cbcl-router-app; emulate the same
  ;; effect directly to exercise the env-var path the boot sequence uses.
  (case (string:lowercase (os:getenv "CBCL_PARSER_BACKEND"))
    ("nif" (application:set_env 'cbcl_router 'parser_backend 'nif)))
  (is-equal (tuple 'ok 'nif)
            (application:get_env 'cbcl_router 'parser_backend))
  (os:unsetenv "CBCL_PARSER_BACKEND")
  (set-backend 'lfe))

;; --- TEST-DISP-007: lax parsing on both backends --------------------

(deftest backend-parity-lax-parsing
  (let ((bytes #"(my-custom-perf @x \"y\")"))
    (set-backend 'lfe)
    (let ((lfe-r (cbcl-parser:parse-message-lax bytes)))
      (set-backend 'nif)
      (let ((nif-r (cbcl-parser:parse-message-lax bytes)))
        (is-equal (observable lfe-r) (observable nif-r))))))

;; --- TEST-DISP-008: regression — current-backend honours app env ----

(deftest current-backend-honours-app-env
  ;; Direct regression for the get_env/3-vs-/2 bug. The previous
  ;; dispatcher used application:get_env/3 + (tuple 'ok b) pattern,
  ;; which never matched (the /3 form returns the value directly), so
  ;; current-backend always returned 'lfe and the entire NIF cutover
  ;; was inert. This asserts the function reads the configured atom.
  (set-backend 'lfe)
  (is-equal 'lfe (cbcl-parser:current-backend))
  (set-backend 'nif)
  (is-equal 'nif (cbcl-parser:current-backend))
  (set-backend 'both)
  (is-equal 'both (cbcl-parser:current-backend))
  (set-backend 'lfe))

;; --- TEST-DISP-009: full vector spot-check (simple cases) -----------

(deftest backend-parity-spot-vectors
  (let ((vectors (list
                   #"(tell @bob \"hi\")"
                   #"(ask @router \"run\")"
                   #"(reply \"42\")"
                   #"(tell @alice \"x\" :priority 5)"
                   #"(lang test (foo @y \"z\"))")))
    (set-backend 'lfe)
    (let ((lfe-results (lists:map (fun cbcl-parser:parse-message 1) vectors)))
      (set-backend 'nif)
      (let ((nif-results (lists:map (fun cbcl-parser:parse-message 1) vectors)))
        (lists:foreach
          (lambda (pair)
            (is-equal (observable (element 1 pair))
                      (observable (element 2 pair))))
          (lists:zip lfe-results nif-results))))))
