;;;; Tests for cbcl-readdress — canonical re-addressing of a routed ask
;;;; (SPEC-012 REQ-004, ADR-006(e)). The hub mints a FRESH canonical frame
;;;; re-addressed to the chosen agent with the receipt threaded — it never
;;;; mutates the producer's signed/submitted bytes. Round-trips through the real
;;;; parser to prove the minted frame is valid canonical CBCL. `rebar3 eunit`.

(defmodule cbcl-readdress-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(defun parse! (bytes)
  (let ((`#(ok ,m) (cbcl-parser:parse-message bytes))) m))

;;; a dialect-wrapped ask is re-addressed to the chosen agent + threaded,
;;; preserving dialect, performative, content, and other params
(deftest test-readdress-dialect-ask
  (let* ((orig (parse! #"(lang arena-v1 (ask @room \"psi\" :n 7))"))
         (`#(ok ,bytes) (cbcl-readdress:readdress orig #"winner" #"r-1" 3))
         (re    (parse! bytes))
         (inner (maps:get 'message re)))
    (is-equal #"arena-v1"               (maps:get 'dialect re))
    (is-equal 'dialect-message          (maps:get 'kind re))
    (is-equal #"ask"                    (maps:get 'performative inner))
    (is-equal #"winner"                 (maps:get 'recipient inner))
    (is-equal (tuple 'string #"psi")    (maps:get 'content inner))
    (is-equal (tuple 'integer 7)        (maps:get #"n" (maps:get 'params inner)))
    (is-equal (tuple 'string #"r-1")    (maps:get #"thread" (maps:get 'params inner)))
    (is-equal (tuple 'integer 3)        (maps:get #"fence" (maps:get 'params inner)))))
