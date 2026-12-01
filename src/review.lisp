;;;; Review: what a session changed, pushing its branch, and where it went on
;;;; the network.

(in-package #:multigr8)

(defparameter +review-script+
  "set -e
cd ~/work 2>/dev/null || { echo 'no work directory'; exit 0; }
base=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || true)
if [ -n \"$base\" ]; then from=$(git merge-base \"$base\" HEAD); else from=$(git rev-list --max-parents=0 HEAD | tail -1); fi
echo \"@@branch $(git branch --show-current)\"
echo \"@@base ${base:-none} $from\"
echo '@@status'
git status --porcelain=v1 -b
echo '@@log'
git log --oneline --no-decorate \"$from..HEAD\" | head -200
echo '@@untracked'
git ls-files --others --exclude-standard | head -500
echo '@@diff'
git -c core.quotepath=off diff --no-color --stat=200 \"$from\"
echo '@@patch'
git -c core.quotepath=off diff --no-color \"$from\" | head -c 4000000
"
  "Shows everything the agent changed since its branch left the remote's default
branch, committed or not, in sections the GUI splits on.")

(defun split-sections (text)
  (let ((sections (obj)) (current nil) (lines '()))
    (flet ((flush () (when current (setf (gethash current sections)
                                         (format nil "~{~A~^~%~}" (reverse lines))))))
      (dolist (line (split-sequence:split-sequence #\Newline text))
        (if (starts-with-p "@@" line)
            (let* ((space (position #\Space line))
                   (key (subseq line 2 space)))
              (flush)
              (setf current key lines '())
              (when space (push (subseq line (1+ space)) lines)))
            (push line lines)))
      (flush))
    sections))

(defun session-review (name)
  (unless (and (get-pod name) (equal (jget (get-pod name) "status" "phase") "Running"))
    (bad-request "start the session to review it"))
  (multiple-value-bind (out failure)
      (exec-run (sessions-namespace) name "agent" (list "sh" "-c" +review-script+))
    (when failure (bad-request "git: ~A" (truncate-string (concatenate 'string out failure) 500)))
    (split-sections out)))

(defun push-branch (name)
  "Push the session's branch to its remote; git's output."
  (multiple-value-bind (out failure)
      (exec-run (sessions-namespace) name "agent"
                (list "sh" "-c" "cd ~/work && git push --porcelain -u origin HEAD 2>&1"))
    (obj "ok" (null failure) "output" out)))

;;; Network history: each session's flow events, kept by the GUI because the
;;; node keeps only its latest few thousand, in memory.

(defparameter +history-limit+ 5000)
(defvar *history* (make-hash-table :test 'equal) "Session name to a list of flow JSON strings.")
(defvar *history-lock* (bt:make-lock "history"))

(defun history-file (name)
  (when-let (dir (config-data-directory *config*))
    (merge-pathnames (format nil "history/~A.jsonl" name) (uiop:ensure-directory-pathname dir))))

(defun summarize-flow (flow)
  "What the history keeps of FLOW."
  (obj "time" (or (jget flow "time") (iso-time))
       "verdict" (or (jget flow "verdict") :null)
       "type" (or (jget flow "type") (jget flow "l7" "type") :null)
       "host" (or (flow-host flow) :null)
       "address" (or (jget flow "destination" "ip") (jget flow "peer") :null)
       "port" (or (jget flow "destination" "port") (jget flow "peerPort") :null)
       "method" (or (jget flow "l7" "method") :null)
       "path" (or (jget flow "l7" "path") :null)
       "status" (or (jget flow "l7" "status") :null)
       "reason" (or (jget flow "reason") (jget flow "dropReason") :null)
       "program" (or (jget flow "program") (jget flow "binary") :null)))

(defun record-flow (name flow)
  (let ((line (to-json (summarize-flow flow))))
    (bt:with-lock-held (*history-lock*)
      (let ((lines (cons line (gethash name *history*))))
        (setf (gethash name *history*) (subseq lines 0 (min (length lines) +history-limit+)))))
    (when-let (file (history-file name))
      (ignore-errors
       (ensure-directories-exist file)
       (with-open-file (out file :direction :output :if-exists :append :if-does-not-exist :create
                                 :external-format :utf-8)
         (write-line line out))))))

(defun load-history (name)
  (when-let (file (history-file name))
    (when (probe-file file)
      (let ((lines (with-open-file (in file :external-format :utf-8)
                     (loop for line = (read-line in nil) while line collect line))))
        (subseq (reverse lines) 0 (min (length lines) +history-limit+))))))

(defun session-history (name)
  (let ((lines (bt:with-lock-held (*history-lock*)
                 (or (gethash name *history*)
                     (setf (gethash name *history*) (load-history name))))))
    (coerce (loop for line in lines
                  for flow = (ignore-errors (parse-json line))
                  when flow collect flow)
            'vector)))

(defun forget-session-history (name)
  (bt:with-lock-held (*history-lock*) (remhash name *history*))
  (when-let (file (history-file name))
    (ignore-errors (delete-file file))))
