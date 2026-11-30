;;; stub-embedder.el --- An offline embedder for the test suites -*- lexical-binding: t; -*-

;;; Commentary:

;; test/run.sh loads this before every suite.  The suites run with
;; ARC_CONFIG pointing nowhere, so without it `arc-embeddings-provider'
;; keeps its default, Ollama on localhost:11434, and every test that
;; indexes or searches fails when no Ollama is running.  This provider
;; needs no server.  Each word of the text adds one to a hashed slot of
;; an `arc-embedding-size' vector, which is then scaled to unit length,
;; so texts that share words land near each other.  That is enough for
;; the suites, which assert on lexical overlap, never on meaning.
;;
;; A test that needs a real model, or a dead one, binds `llm-embedding'
;; itself, and that binding still wins.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'llm-fake)

(defun arc-test-stub-embedding (text)
  "Return a unit-length bag-of-words vector for TEXT."
  (let* ((size (if (boundp 'arc-embedding-size) arc-embedding-size 768))
         (v (make-vector size 0.0)))
    (dolist (word (split-string (downcase text) "[^[:alnum:]]+" t))
      (let ((i (mod (sxhash-equal word) size)))
        (aset v i (1+ (aref v i)))))
    (let ((norm (sqrt (seq-reduce (lambda (acc x) (+ acc (* x x))) v 0.0))))
      (if (zerop norm)
          (progn (aset v 0 1.0) v)
        (cl-map 'vector (lambda (x) (/ x norm)) v)))))

(setq arc-embeddings-provider (make-llm-fake))

;; `llm-fake' calls its embedding action with no arguments, so the action
;; cannot see the text.  This method replaces the fake's own.
(cl-defmethod llm-embedding ((_provider llm-fake) string)
  (arc-test-stub-embedding string))

(provide 'stub-embedder)
;;; stub-embedder.el ends here
