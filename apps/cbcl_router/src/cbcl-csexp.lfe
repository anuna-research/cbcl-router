;;;; RFC 9804 canonical S-expression (CSEXP) parser + serializer.
;;;;
;;;; Grammar:
;;;;   csexp         = octet-string / list / hinted
;;;;   octet-string  = length ":" <that-many-bytes>
;;;;   length        = 1*DIGIT   (no leading zero except for "0")
;;;;   list          = "(" *csexp ")"
;;;;   hinted        = "[" octet-string "]" csexp
;;;;
;;;; No whitespace anywhere (except inside octet-strings).
;;;;
;;;; AST shape (kept distinct from cbcl-parser's advanced-form AST):
;;;;   {octet-string, Bytes}             where Bytes is a binary
;;;;   {hinted, HintBytes, InnerAst}
;;;;   {list, [csexp, ...]}

(defmodule cbcl-csexp
  (export
    (parse 1)      ; Binary -> {ok, AST} | {error, Reason}
    (serialize 1)  ; AST -> Binary
    (round-trip 1)))

;; --------------------------------------------------------------------
;; public API
;; --------------------------------------------------------------------

(defun parse (bytes)
  (case (catch (parse-csexp (binary_to_list bytes)))
    ((tuple 'ok ast rest)
     (case rest
       (() (tuple 'ok ast))
       (_  (tuple 'error 'trailing-input))))
    ((tuple 'error reason) (tuple 'error reason))
    (other                 (tuple 'error (tuple 'parser-crash other)))))

(defun serialize (ast)
  (case ast
    ((tuple 'octet-string bytes)
     (iolist_to_binary
       (list (integer_to_binary (byte_size bytes)) #":" bytes)))
    ((tuple 'hinted hint value)
     (iolist_to_binary
       (list #"["
             (integer_to_binary (byte_size hint)) #":" hint
             #"]"
             (serialize value))))
    ((tuple 'list items)
     (iolist_to_binary
       (list #"("
             (lists:map #'serialize/1 items)
             #")")))))

(defun round-trip (bytes)
  (case (parse bytes)
    ((tuple 'ok ast) (serialize ast))
    ((tuple 'error reason) (error reason))))

;; --------------------------------------------------------------------
;; recursive descent over a list of integer codepoints
;; --------------------------------------------------------------------

(defun parse-csexp
  ((())
   (throw (tuple 'error 'empty-input)))
  (((cons 40 rest))                                          ; `(`
   (parse-list rest '()))
  (((cons 91 rest))                                          ; `[`  — hinted
   (parse-hinted rest))
  (((cons c rest))
   (cond
     ((andalso (>= c 48) (=< c 57))
      (read-octet-string (cons c rest)))
     ('true
      (throw (tuple 'error 'invalid-character))))))

(defun parse-list (chars acc)
  (case chars
    (()
     (throw (tuple 'error 'unclosed-list)))
    ((cons 41 rest)                                          ; `)`
     (tuple 'ok (tuple 'list (lists:reverse acc)) rest))
    (_
     (case (parse-csexp chars)
       ((tuple 'ok item rest)
        (parse-list rest (cons item acc)))
       (err (throw err))))))

(defun parse-hinted (chars)
  (case (read-octet-string chars)
    ((tuple 'ok (tuple 'octet-string hint-bytes) rest)
     (case rest
       ((cons 93 rest2)                                      ; `]`
        (case (parse-csexp rest2)
          ((tuple 'ok value rest3)
           (tuple 'ok (tuple 'hinted hint-bytes value) rest3))
          (err (throw err))))
       (_ (throw (tuple 'error 'unclosed-hint)))))))

;; Reads a single octet-string. Returns {ok, {octet-string, Binary}, Rest}.
(defun read-octet-string (chars)
  (read-length chars '()))

(defun read-length (chars digit-acc)
  (case chars
    (()
     (throw (tuple 'error 'length-without-colon)))
    ((cons 58 rest)                                          ; `:`
     (case digit-acc
       (()
        (throw (tuple 'error 'missing-length)))
       (_
        (let ((digits (lists:reverse digit-acc)))
          (cond
            ((andalso (> (length digits) 1)
                      (=:= 48 (car digits)))
             (throw (tuple 'error 'leading-zero)))
            ('true
             (let* ((n (list_to_integer digits))
                    (total (length rest)))
               (if (< total n)
                 (throw (tuple 'error 'truncated-data))
                 (let* ((bytes (lists:sublist rest n))
                        (after (lists:nthtail n rest)))
                   (tuple 'ok
                          (tuple 'octet-string (list_to_binary bytes))
                          after))))))))))
    ((cons c rest)
     (if (andalso (>= c 48) (=< c 57))
       (read-length rest (cons c digit-acc))
       (throw (tuple 'error 'invalid-length-character))))))
