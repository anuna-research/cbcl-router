;;;; Prometheus /metrics scrape endpoint (OBS-003..005, NFR-003).
;;;; Returns text-format exposition that prometheus_text_format:format/0
;;;; produces from all declared metrics.

(defmodule cbcl-auth-shell-metrics-handler
  (export
    (init 2)
    (terminate 3)))

(defun init (req state)
  (let* ((body (case (catch (prometheus_text_format:format))
                 (`#('EXIT ,_) #"")
                 (b            b)))
         (req2 (cowboy_req:reply
                 200
                 (map #"content-type" #"text/plain; version=0.0.4")
                 body
                 req)))
    (tuple 'ok req2 state)))

(defun terminate (_reason _req _state) 'ok)
