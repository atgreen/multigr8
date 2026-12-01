(defpackage #:multigr8/tests
  (:use #:cl #:fiveam #:multigr8)
  (:export #:run-tests))

(in-package #:multigr8/tests)

(def-suite multigr8)

(defun run-tests ()
  (let ((result (run 'multigr8)))
    (explain! result)
    (unless (results-status result)
      (uiop:quit 1))))
