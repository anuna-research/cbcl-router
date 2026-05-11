;;;; Dialect store gen_server (SPEC-009 slice 1).
;;;;
;;;; Content-addressed registry of CBCL dialect definitions. Agents
;;;; publish dialects via `(meta (teach @router (define ...)))`; the
;;;; router stores the inner `(define ...)` form keyed by sha256 of
;;;; its canonical rendering.
;;;;
;;;; Table shape: {digest, name, sexpr, body, principal, registered_at}
;;;; - digest        :: binary (lowercase hex sha256 of canonical body)
;;;; - name          :: binary (extracted from the define form)
;;;; - sexpr         :: term (parsed inner-define SExpr — kept so the
;;;;                   router can re-teach it without re-parsing)
;;;; - body          :: binary (canonical render of sexpr — what the
;;;;                   digest hashes; also what's emitted on re-teach)
;;;; - principal     :: binary | undefined (who taught it)
;;;; - registered_at :: integer (microseconds, system_time)
;;;;
;;;; Name → latest-digest resolution lives in gen_server state so
;;;; `speak?` queries can answer by name (frames carry the name, not
;;;; the digest). Latest-write-wins for now; versioned routing is
;;;; future work.
;;;;
;;;; Persistence: in-memory only. Lost on restart. Mirrors
;;;; cbcl-storage's current shape; both promote to Mnesia together.

(defmodule cbcl-dialect-store
  (behaviour gen_server)
  (export
    (start_link 0)
    (teach 3)
    (fetch 1)
    (resolve-name 1)
    (list-all 0))
  (export
    (init 1)
    (handle_call 3)
    (handle_cast 2)
    (handle_info 2)
    (terminate 2)
    (code_change 3)))

(defun TABLE () 'cbcl-dialects)

;; --------------------------------------------------------------------
;; API
;; --------------------------------------------------------------------

(defun start_link ()
  (gen_server:start_link (tuple 'local 'cbcl-dialect-store) (MODULE) '() '()))

;; Store a taught dialect. `sexpr` is the parsed `(define ...)` form
;; from cbcl-parser. Returns {ok, Digest}. Idempotent under content
;; addressing — re-teaching identical content returns the same digest.
(defun teach (name sexpr principal)
  (gen_server:call 'cbcl-dialect-store
    (tuple 'teach name sexpr principal)))

;; Lookup by digest. Returns {ok, Row} | {error, not-found}.
(defun fetch (digest)
  (case (ets:lookup (TABLE) digest)
    (() (tuple 'error 'not-found))
    ((cons row _) (tuple 'ok row))))

;; Resolve a dialect name to its current digest. Used by `speak?`.
(defun resolve-name (name)
  (gen_server:call 'cbcl-dialect-store (tuple 'resolve name)))

;; List all registered dialects as a list of
;; {digest, name, principal, registered_at} tuples.
(defun list-all ()
  (lists:map
    (lambda (row)
      (tuple (element 1 row)
             (element 2 row)
             (element 5 row)
             (element 6 row)))
    (ets:tab2list (TABLE))))

;; --------------------------------------------------------------------
;; gen_server callbacks
;; --------------------------------------------------------------------

(defun init (_args)
  (ets:new (TABLE)
    (list 'set 'protected 'named_table
          (tuple 'keypos 1)
          (tuple 'read_concurrency 'true)))
  (tuple 'ok (map 'name-index (map))))

(defun handle_call
  (((tuple 'teach name sexpr principal) _from state)
   (let* ((body      (cbcl-sexpr-render:render sexpr))
          (digest    (compute-digest body))
          (now       (erlang:system_time 'microsecond))
          (row       (tuple digest name sexpr body principal now))
          (index0    (maps:get 'name-index state (map)))
          (index1    (maps:put name digest index0)))
     (ets:insert (TABLE) row)
     (tuple 'reply (tuple 'ok digest) (maps:put 'name-index index1 state))))
  (((tuple 'resolve name) _from state)
   (let ((index (maps:get 'name-index state (map))))
     (case (maps:find name index)
       ((tuple 'ok digest) (tuple 'reply (tuple 'ok digest) state))
       ('error             (tuple 'reply (tuple 'error 'not-found) state)))))
  ((_ _from state)
   (tuple 'reply (tuple 'error 'unknown) state)))

(defun handle_cast (_msg state) (tuple 'noreply state))
(defun handle_info (_info state) (tuple 'noreply state))
(defun terminate (_reason _state) 'ok)
(defun code_change (_old state _extra) (tuple 'ok state))

(defun compute-digest (body)
  (binary:encode_hex (crypto:hash 'sha256 body) 'lowercase))
