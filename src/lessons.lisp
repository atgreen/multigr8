;;;; Shared lessons (docs/prd.md, Phase 10; multigr8-uuz.3): what a project's
;;;; sessions should know, told to each new one. A project's lessons are a key of
;;;; the ConfigMap multigr8-lessons, a Markdown list; the repository's own
;;;; .multigr8/lessons.md, when it has one, the agent reads itself. Review's Send
;;;; back offers to keep its notes as a lesson.

(in-package #:multigr8)

(defparameter +lessons-config-map+ "multigr8-lessons")
(defparameter +lessons-max+ 8000 "Characters of lessons a project keeps; the oldest go first.")

(defun lessons-key (project) (slug project :max 120))

(defun prompt-with-lessons (prompt repo lessons)
  "PROMPT as the agent is given it: with its project's LESSONS, and, for a
repository, a word to read its .multigr8/lessons.md. A session without a prompt is
someone's to drive, and gets none."
  (if (or (null prompt) (zerop (length prompt)))
      (or prompt "")
      (with-output-to-string (out)
        (write-string prompt out)
        (when (and lessons (plusp (length lessons)))
          (format out "~%~%Lessons from earlier sessions in this project (kept by multigr8):~%~A" lessons))
        (when (and repo (plusp (length repo)))
          (format out "~%~%If the repository has .multigr8/lessons.md, read it before you start.")))))

(defun add-lesson (text lesson day)
  "TEXT with LESSON added as a list item dated DAY, dropping the oldest past
+LESSONS-MAX+."
  (let ((lesson (string-trim '(#\Space #\Tab #\Newline #\Return) (or lesson ""))))
    (when (zerop (length lesson)) (bad-request "a lesson needs some words"))
    (when (> (length lesson) 2000) (bad-request "a lesson is a line or two, not ~D characters" (length lesson)))
    (let ((lines (append (remove "" (uiop:split-string (or text "") :separator '(#\Newline)) :test #'string=)
                         (list (format nil "- ~A (~A)" (substitute #\Space #\Newline lesson) day)))))
      (loop while (and (cdr lines) (> (reduce #'+ lines :key (lambda (l) (1+ (length l)))) +lessons-max+))
            do (pop lines))
      (format nil "~{~A~%~}" lines))))

(defun lessons-path () (ns-path (sessions-namespace) "configmaps" +lessons-config-map+))

(defvar *lessons-cache* nil "The lessons ConfigMap's data, and when it was read.")

(defun all-lessons (&key fresh)
  "Every project's lessons, by key, read at most every 30 s unless FRESH."
  (with-home
    (let ((cached *lessons-cache*))
      (if (and cached (not fresh) (< (- (get-universal-time) (cdr cached)) 30))
          (car cached)
          (let ((data (or (ignore-errors
                           (handler-case (jget (kube-request "GET" (lessons-path)) "data")
                             (kube-error (e) (if (eql 404 (kube-error-status e)) (obj) (error e)))))
                          (obj))))
            (setf *lessons-cache* (cons data (get-universal-time)))
            data)))))

(defun project-lessons (project)
  (and project (let ((text (jget (all-lessons) (lessons-key project)))) (and (stringp text) text))))

(defun keep-lesson (project lesson)
  "Add LESSON to PROJECT's lessons; the project's lessons now."
  (with-home
    (unless (and (stringp project) (plusp (length project))) (bad-request "a lesson is for a project"))
    (let* ((key (lessons-key project))
           (text (add-lesson (jget (all-lessons :fresh t) key) lesson (subseq (iso-time) 0 10)))
           (data (obj key text)))
      (handler-case (kube-merge-patch (lessons-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +lessons-config-map+
                                                   "labels" (obj "app.kubernetes.io/managed-by" "multigr8"))
                                   "data" data))))
      (setf *lessons-cache* nil)
      (obj "project" project "lessons" text))))
