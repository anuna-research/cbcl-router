;;;; Minimum CBCL parser — recursive descent over a character list.
;;;;
;;;; Covers Layer 1 (s-expressions) + enough of Layer 2 to recognise:
;;;;   (lang <dialect-name> <simple-message>)
;;;;   (<performative> [@<recipient>] <content> [:key val ...])
;;;;
;;;; Implementation note: operates on a list of integer codepoints
;;;; (`binary_to_list/1`), which is cheaper than binary pattern
;;;; matching for this small grammar and easier to read in LFE.
;;;;
;;;; TODO(diff-testing): validate against ../cbcl-rs/test-vectors/
;;;; and cbcl-rs/fuzz/ outputs.

(defmodule cbcl-parser
  (export
    (parse 1)          ; Binary -> {ok, AST} | {error, Reason}
    (parse-message 1)))  ; Binary -> {ok, Message} | {error, Reason}

;; --------------------------------------------------------------------
;; public entry points
;; --------------------------------------------------------------------

(defun parse (bytes)
  (case (catch (parse-expr (skip-ws (binary_to_list bytes))))
    ((tuple 'ok ast rest)
     (case (skip-ws rest)
       (()                    (tuple 'ok ast))
       (_                     (tuple 'error 'trailing-input))))
    ((tuple 'error reason)   (tuple 'error reason))
    (other                   (tuple 'error (tuple 'parser-crash other)))))

(defun parse-message (bytes)
  (case (parse bytes)
    ((tuple 'ok ast) (ast->message ast))
    (err             err)))

;; --------------------------------------------------------------------
;; recursive descent — returns {ok, AST, RestChars}
;; --------------------------------------------------------------------

(defun parse-expr
  ((())                     (throw (tuple 'error 'empty-input)))
  (((cons 40 rest))                                        ; `(`
   (parse-list rest '()))
  (((cons 34 rest))                                        ; `"`
   (parse-string rest '()))
  (((cons 58 rest))                                        ; `:`
   (parse-keyword rest))
  (((cons 64 rest))                                        ; `@`
   (parse-recipient rest))
  (((cons 35 (cons 116 rest)))                             ; `#t`
   (tuple 'ok (tuple 'boolean 'true) rest))
  (((cons 35 (cons 102 rest)))                             ; `#f`
   (tuple 'ok (tuple 'boolean 'false) rest))
  ((chars)
   (cond
    ((digit-start? chars) (parse-number chars))
    ((minus-digit? chars) (parse-number chars))
    ('true                 (parse-symbol chars)))))

(defun parse-list (chars acc)
  (let ((stripped (skip-ws chars)))
    (case stripped
      ((cons 41 rest)                                      ; `)`
       (tuple 'ok (cons 'list (lists:reverse acc)) rest))
      (_
       (case (parse-expr stripped)
         ((tuple 'ok item rest)
          (parse-list rest (cons item acc)))
         (err (throw err)))))))

(defun parse-string
  ((() _acc)
   (throw (tuple 'error 'unterminated-string)))
  (((cons 34 rest) acc)                                    ; closing `"`
   (tuple 'ok
          (tuple 'string (list_to_binary (lists:reverse acc)))
          rest))
  (((cons 92 (cons c rest)) acc)                           ; escape `\`
   (parse-string rest (cons (escape-char c) acc)))
  (((cons c rest) acc)
   (parse-string rest (cons c acc))))

(defun parse-keyword (chars)
  (case (take-symbol-chars chars '())
    ((tuple '() _)
     (throw (tuple 'error 'bare-colon)))
    ((tuple name rest)
     (tuple 'ok (tuple 'keyword (list_to_binary name)) rest))))

(defun parse-recipient (chars)
  (case (take-symbol-chars chars '())
    ((tuple name rest)
     (tuple 'ok (tuple 'recipient (list_to_binary name)) rest))))

(defun parse-symbol (chars)
  (case (take-symbol-chars chars '())
    ((tuple name rest)
     (tuple 'ok (tuple 'symbol (list_to_binary name)) rest))))

(defun parse-number (chars)
  (case (take-digits chars '())
    ((tuple digits rest)
     (tuple 'ok (tuple 'integer (list_to_integer digits)) rest))))

;; --------------------------------------------------------------------
;; AST → Message (Layer 2)
;; --------------------------------------------------------------------

(defun ast->message (ast)
  (case ast
    ((cons 'list (cons (tuple 'symbol #"lang")
                       (cons (tuple 'symbol dialect)
                             (cons inner '()))))
     (case (ast->simple-message inner)
       ((tuple 'ok msg)
        (tuple 'ok (map 'kind    'dialect-message
                        'dialect dialect
                        'message msg)))
       (err err)))
    ((cons 'list _)
     (ast->simple-message ast))
    (_
     (tuple 'error 'not-a-message))))

(defun ast->simple-message (ast)
  (case ast
    ((cons 'list (cons (tuple 'symbol perf) rest))
     (tuple 'ok (parse-simple-body perf rest)))
    (_
     (tuple 'error 'not-a-simple-message))))

(defun parse-simple-body (perf items)
  (let* ((recipient-rest (extract-recipient items))
         (recipient      (element 1 recipient-rest))
         (rest1          (element 2 recipient-rest))
         (content-params (extract-content-params rest1)))
    (map 'kind         'simple-message
         'performative perf
         'recipient    recipient
         'content      (element 1 content-params)
         'params       (element 2 content-params))))

(defun extract-recipient
  (((cons (tuple 'recipient name) rest))
   (tuple name rest))
  ((items)
   (tuple 'undefined items)))

(defun extract-content-params
  (((cons content rest))
   (tuple content (params->map rest (map))))
  ((())
   (tuple 'undefined (map))))

(defun params->map
  ((() acc) acc)
  (((cons (tuple 'keyword k) (cons v rest)) acc)
   (params->map rest (maps:put k v acc)))
  (((cons _expr rest) acc)
   (params->map rest acc)))

;; --------------------------------------------------------------------
;; helpers
;; --------------------------------------------------------------------

(defun skip-ws
  ((()) '())
  (((cons 32 rest)) (skip-ws rest))                        ; space
  (((cons 9  rest)) (skip-ws rest))                        ; tab
  (((cons 10 rest)) (skip-ws rest))                        ; LF
  (((cons 13 rest)) (skip-ws rest))                        ; CR
  ((chars) chars))

(defun take-symbol-chars
  ((() acc)
   (tuple (lists:reverse acc) '()))
  (((cons c rest) acc)
   (if (symbol-char? c)
     (take-symbol-chars rest (cons c acc))
     (tuple (lists:reverse acc) (cons c rest)))))

(defun take-digits
  ((() acc)
   (tuple (lists:reverse acc) '()))
  (((cons c rest) acc)
   (if (or (digit? c)
           (andalso (=:= acc '()) (=:= c 45)))             ; leading `-`
     (take-digits rest (cons c acc))
     (tuple (lists:reverse acc) (cons c rest)))))

(defun digit? (c)
  (andalso (>= c 48) (=< c 57)))                           ; 48..57 = 0..9

(defun digit-start?
  (((cons c _)) (digit? c))
  ((_) 'false))

(defun minus-digit?
  (((cons 45 (cons c _))) (digit? c))
  ((_) 'false))

(defun symbol-char? (c)
  (orelse (andalso (>= c 97) (=< c 122))                   ; a..z
          (andalso (>= c 65) (=< c 90))                    ; A..Z
          (digit? c)
          (lists:member c '(95 45 46 47 33 63 43 42 60 62 61))))
;; 95 _  45 -  46 .  47 /  33 !  63 ?  43 +  42 *  60 <  62 >  61 =

(defun escape-char (c)
  (case c
    (110 10)       ; n  → LF
    (114 13)       ; r  → CR
    (116 9)        ; t  → TAB
    (34  34)       ; "  → "
    (92  92)       ; \  → \
    (other other)))
