;;;; Tests for the ingress RFC 9457 Problem Details body (SPEC-012 CON-003/CON-005).

(defmodule cbcl-ingress-problem-tests
  (behaviour ltest-unit)
  (export all))

(include-lib "ltest/include/ltest-macros.lfe")

(deftest test-problem-body-rfc9457-shape
  (let ((obj (jsx:decode (cbcl-ingress-handler:problem-body 503 #"no-handler" 'no-handler)
                         (list (tuple 'return_maps 'true)))))
    (is-equal 503         (maps:get #"status" obj))
    (is-equal #"no-handler" (maps:get #"title" obj))
    (is-equal #"https://cbcl.dev/problems/no-handler" (maps:get #"type" obj))
    (is (=/= 'undefined (maps:get #"detail" obj 'undefined)))))

;;; REQ-006: 429 RateLimit headers carry retry-after + reset (RFC 6585 + draft)
(deftest test-ratelimit-headers
  (let ((h (cbcl-ingress-handler:ratelimit-headers 30)))
    (is-equal #"30" (maps:get #"retry-after" h))
    (is-equal #"30" (maps:get #"ratelimit-reset" h))
    (is-equal #"0"  (maps:get #"ratelimit-remaining" h))))
