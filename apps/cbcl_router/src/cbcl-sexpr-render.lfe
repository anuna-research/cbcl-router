;;;; Minimal canonical CBCL renderer for the LFE-shape SExpr AST that
;;;; cbcl-erl produces inside `dialect_def`. Used to canonicalise the
;;;; inner `(define ...)` form so SPEC-009 digests are stable
;;;; content-addresses (identical definitions → identical digest)
;;;; regardless of source whitespace.
;;;;
;;;; This is a stop-gap: cbcl-erl does not yet expose a canonical
;;;; serializer. When it does, replace this with that call.
;;;;
;;;; AST shape (mirrors what nif->lfe-meta sees):
;;;;   - {symbol, Bin}    -> Bin
;;;;   - {keyword, Bin}   -> ":Bin"   (cbcl-erl tags `:base` etc.;
;;;;                         dialect definitions like (define foo :base
;;;;                         cbcl) carry keyword atoms that must round-
;;;;                         trip into valid CBCL, not Erlang term form)
;;;;   - {string, Bin}    -> "<escaped>"
;;;;   - bare binary      -> "<escaped>"   (cbcl-erl encodes
;;;;                         Atom::Str as a bare binary inside
;;;;                         dialect_def, not as {string, ...} — that
;;;;                         tag is for the simple-message keyword
;;;;                         params view. Without this clause a string
;;;;                         literal in a taught define rendered as
;;;;                         <<"hello">> via io_lib:format, corrupting
;;;;                         the digest + teach-back bytes.)
;;;;   - {integer, N}     -> integer_to_binary
;;;;   - {float, F}       -> io_lib:format("~p")
;;;;   - {boolean, true}  -> "true"
;;;;   - {boolean, false} -> "false"
;;;;   - bare cons-list   -> "(" + join(" ") + ")"
;;;;   - {list, [...]}    -> same (the tagged form is also accepted
;;;;                         for tolerance against nif-content->ast
;;;;                         which uses the cons-'list form)

(defmodule cbcl-sexpr-render
  (export (render 1)))

(defun render
  (((tuple 'symbol s))    s)
  (((tuple 'keyword s))   (iolist_to_binary (list #":" s)))
  (((tuple 'string s))    (iolist_to_binary (list #"\"" (escape s) #"\"")))
  (((tuple 'integer n))   (integer_to_binary n))
  (((tuple 'float f))     (iolist_to_binary (io_lib:format "~p" (list f))))
  (((tuple 'boolean 'true))  #"true")
  (((tuple 'boolean 'false)) #"false")
  (((cons 'list items))   (render-list items))
  ((b) (when (is_binary b))
   (iolist_to_binary (list #"\"" (escape b) #"\"")))
  ((items) (when (is_list items)) (render-list items))
  ((other) (iolist_to_binary (io_lib:format "~p" (list other)))))

(defun render-list (items)
  (let ((rendered (lists:map #'render/1 items)))
    (iolist_to_binary
      (list #"(" (lists:join #" " rendered) #")"))))

(defun escape (b)
  (binary:replace
    (binary:replace b #"\\" #"\\\\" (list 'global))
    #"\"" #"\\\"" (list 'global)))
