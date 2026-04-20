;;;; Cowboy handler for GET /receipts/:receipt_id.
;;;;
;;;; Returns the full message sequence for a receipt as
;;;; newline-delimited canonical CBCL bytes (Content-Type:
;;;; application/cbcl), ordered by seq.
;;;;
;;;; 404 if the receipt is unknown.

(defmodule cbcl-receipt-handler
  (export
    (init 2)))

(defun init (req state)
  (let ((receipt-id (cowboy_req:binding 'receipt_id req)))
    (case (cbcl-storage:get-receipt receipt-id)
      ((tuple 'ok ())
       (respond-404 receipt-id req state))
      ((tuple 'ok rows)
       (let* ((sorted (lists:keysort 1 rows))
              (body   (rows->body sorted)))
         (respond-cbcl body req state)))
      (_
       (respond-500 req state)))))

(defun rows->body (rows)
  (iolist_to_binary
    (lists:map
      (lambda (row) (list (element 3 row) #"\n"))
      rows)))

(defun respond-cbcl (body req state)
  (let ((req1 (cowboy_req:reply
                200
                (map #"content-type" #"application/cbcl")
                body
                req)))
    (tuple 'ok req1 state)))

(defun respond-404 (receipt-id req state)
  (let* ((body (jsx:encode
                 (map #"type"   #"https://cbcl.dev/problems/receipt-not-found"
                      #"status" 404
                      #"detail" (iolist_to_binary
                                  (list #"receipt not found: " receipt-id)))))
         (req1 (cowboy_req:reply
                 404
                 (map #"content-type" #"application/problem+json")
                 body
                 req)))
    (tuple 'ok req1 state)))

(defun respond-500 (req state)
  (let ((req1 (cowboy_req:reply 500 req)))
    (tuple 'ok req1 state)))
