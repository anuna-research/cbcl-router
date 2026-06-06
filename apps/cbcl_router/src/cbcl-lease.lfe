;;;; cbcl-lease: the pure exactly-once correlation/fencing decision for routed
;;;; asks (SPEC-012 REQ-007, CON-003, ADR-007).
;;;;
;;;; A dispatched ask opens a lease bound to (receipt, agent-id, pid) and a
;;;; strictly-monotonic fence. A reply satisfies the receipt ONLY if it matches
;;;; all three identity fields AND bears the current fence, and only ONE reply
;;;; may satisfy a receipt. On redispatch the hub bumps the fence (bump/1) so the
;;;; previous agent's late reply carries a stale fence and is rejected — this is
;;;; what makes failover safe (no double-acceptance). Pid match subsumes the
;;;; session guard (a reconnect is a new pid). Pure; the dispatcher holds the
;;;; lease in ETS and wires heartbeats/redispatch around this decision.

(defmodule cbcl-lease
  (export
    (new 4)
    (fence 1)
    (bump 1)
    (satisfy 1)
    (accept? 5)))

(defun new (receipt agent-id pid fence)
  (map 'receipt   receipt
       'agent_id  agent-id
       'pid       pid
       'fence     fence
       'satisfied 'false))

(defun fence (lease) (maps:get 'fence lease))

;; redispatch: strictly-monotonic fence bump; the lease is open again
(defun bump (lease)
  (maps:merge lease (map 'fence (+ 1 (maps:get 'fence lease)) 'satisfied 'false)))

;; mark the receipt satisfied — no further reply may be accepted
(defun satisfy (lease) (maps:put 'satisfied 'true lease))

;; accept?(Lease, Receipt, AgentId, Pid, Fence) -> 'ok | {error, Reason}
;; Reason :: already-satisfied | wrong-receipt | wrong-agent | wrong-pid | stale-fence
(defun accept? (lease receipt agent-id pid fence)
  (cond
    ((=:= (maps:get 'satisfied lease) 'true) (tuple 'error 'already-satisfied))
    ((=/= (maps:get 'receipt lease) receipt) (tuple 'error 'wrong-receipt))
    ((=/= (maps:get 'agent_id lease) agent-id) (tuple 'error 'wrong-agent))
    ((=/= (maps:get 'pid lease) pid) (tuple 'error 'wrong-pid))
    ((=/= (maps:get 'fence lease) fence) (tuple 'error 'stale-fence))
    ('true 'ok)))
