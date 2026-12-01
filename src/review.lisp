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

(defparameter +summary-script+
  "cd ~/work 2>/dev/null || exit 0
base=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || true)
if [ -n \"$base\" ]; then from=$(git merge-base \"$base\" HEAD); else from=$(git rev-list --max-parents=0 HEAD | tail -1); fi
echo \"branch $(git branch --show-current)\"
echo \"commits $(git rev-list --count \"$from..HEAD\")\"
echo \"upstream $(git rev-list --count '@{u}..HEAD' 2>/dev/null || echo none)\"
echo \"head $(git rev-parse HEAD)\"
git -c core.quotepath=off diff --numstat \"$from\" | sed 's/^/file /'
git ls-files --others --exclude-standard | head -200 | sed 's/^/new /'
"
  "What a session changed, in lines PARSE-SUMMARY reads: its branch, commits since the
default branch, how many of them aren't pushed, and each file with lines added and
removed, untracked ones too.")

(defun parse-summary (text)
  "A summary object from +SUMMARY-SCRIPT+'s TEXT."
  (let ((branch "") (head nil) (commits 0) (unpushed nil) (files '()) (insertions 0) (deletions 0))
    (dolist (line (split-sequence:split-sequence #\Newline text))
      ;; file ADDED<tab>REMOVED<tab>PATH, as git diff --numstat prints it after the prefix.
      (let ((fields (and (starts-with-p "file " line) (split-sequence:split-sequence #\Tab (subseq line 5)))))
        (cond ((starts-with-p "branch " line) (setf branch (subseq line 7)))
              ((starts-with-p "head " line) (setf head (subseq line 5)))
              ((starts-with-p "commits " line) (setf commits (or (parse-integer line :start 8 :junk-allowed t) 0)))
              ((starts-with-p "upstream " line) (setf unpushed (parse-integer line :start 9 :junk-allowed t)))
              ((= 3 (length fields))
               (let ((added (parse-integer (first fields) :junk-allowed t))
                     (removed (parse-integer (second fields) :junk-allowed t)))
                 (incf insertions (or added 0))
                 (incf deletions (or removed 0))
                 (push (obj "path" (third fields) "added" (or added :null) "removed" (or removed :null)) files)))
              ((and (starts-with-p "new " line) (> (length line) 4))
               (push (obj "path" (subseq line 4) "added" :null "removed" :null "new" t) files)))))
    (obj "branch" branch "head" (or head :null) "commits" commits
         "pushed" (and unpushed t) "unpushed" (or unpushed :null)
         "insertions" insertions "deletions" deletions
         "files" (coerce (nreverse files) 'vector))))

(defun session-summary (name)
  "What session NAME changed (PARSE-SUMMARY), kept until its state changes; asked of
its Pod only when it runs."
  (let* ((record (or (session-record name) (bad-request "no session ~A" name)))
         (key (format nil "~A|~A" (session-state record) (session-since record))))
    (or (and (equal key (session-summary-key record)) (session-summary-cache record))
        (progn
          (unless (equal "Running" (jget (session-pod record) "status" "phase"))
            (return-from session-summary (or (session-summary-cache record)
                                             (bad-request "start the session to see what it changed"))))
          (multiple-value-bind (out failure)
              (exec-run (sessions-namespace) name "agent" (list "sh" "-c" +summary-script+))
            (when failure (bad-request "git: ~A" (truncate-string (format nil "~A ~A" out failure) 300)))
            (let ((summary (parse-summary out)))
              (with-state (setf (session-summary-cache record) summary
                                (session-summary-key record) key))
              summary))))))

(defparameter +check-script+
  "cd ~/work 2>/dev/null || { echo '@@none'; exit 0; }
if [ -x .multigr8/check ]; then
  out=$(.multigr8/check 2>&1); status=$?
  printf '%s\\n' \"$out\" | tail -c 4000
  echo \"@@exit $status\"
else
  echo '@@none'
fi"
  "Run the repository's own check, .multigr8/check, if it has one: its output's end,
then its exit status, as PARSE-CHECK-OUTPUT reads them (multigr8-5co.2).")

(defun parse-check-output (text)
  "The check's verdict, passed, failed or none, and its output, from +CHECK-SCRIPT+."
  (let* ((lines (split-sequence:split-sequence #\Newline (string-right-trim '(#\Newline) text)))
         (last (car (last lines)))
         (output (format nil "~{~A~^~%~}" (butlast lines))))
    (cond ((equal last "@@none") (values "none" ""))
          ((and last (starts-with-p "@@exit " last))
           (values (if (equal (subseq last 7) "0") "passed" "failed") output))
          (t (values "failed" text)))))

(defun run-check (name)
  "Start session NAME's own check in the background; its result goes on the session."
  (let ((record (or (session-record name) (bad-request "no session ~A" name))))
    (unless (equal "Running" (jget (session-pod record) "status" "phase"))
      (bad-request "start the session to run its check"))
    (setf (session-check record) (obj "status" "running" "time" (iso-time) "output" ""))
    (spawn (format nil "check ~A" name)
           (lambda ()
             (let ((result (handler-case
                               (multiple-value-bind (out failure)
                                   (exec-run (sessions-namespace) name "agent"
                                             (list "sh" "-c" +check-script+))
                                 (if failure
                                     (obj "status" "failed" "output" (format nil "~A~%~A" out failure))
                                     (multiple-value-bind (status output) (parse-check-output out)
                                       (obj "status" status "output" output))))
                             (error (e) (obj "status" "failed" "output" (princ-to-string e))))))
               (setf (gethash "time" result) (iso-time)
                     (session-check record) result))))
    (session-check record)))

(defun github-verdict (status runs)
  "One verdict from GitHub's combined STATUS and check RUNS of a commit: failed if
anything failed, pending if anything is still to finish, passed if something passed,
none if there is nothing."
  (let* ((runs (jlist runs "check_runs"))
         (conclusions (mapcar (lambda (run) (jget run "conclusion")) runs))
         (statuses (or (jget status "total_count") 0))
         (state (jget status "state")))
    (cond ((or (and (plusp statuses) (member state '("failure" "error") :test #'equal))
               (some (lambda (c) (member c '("failure" "timed_out" "cancelled" "action_required") :test #'equal))
                     conclusions))
           "failed")
          ((or (and (plusp statuses) (equal state "pending"))
               (some (lambda (run) (not (equal (jget run "status") "completed"))) runs))
           "pending")
          ((or (and (plusp statuses) (equal state "success"))
               (some (lambda (c) (equal c "success")) conclusions))
           "passed")
          (t "none"))))

(defun github-get (path token)
  (multiple-value-bind (status headers body)
      (http-request "GET" (format nil "https://api.github.com~A" path)
                    :headers (append '(("Accept" . "application/vnd.github+json") ("User-Agent" . "multigr8"))
                                     (and token `(("Authorization" . ,(format nil "Bearer ~A" token))))))
    (declare (ignore headers))
    (and (= status 200) (parse-json (from-utf8 body)))))

(defun github-checks (name)
  "GitHub's verdict on session NAME's pushed head, or none when it isn't pushed to GitHub."
  (let* ((summary (ignore-errors (session-summary name)))
         (record (session-record name))
         (repo (github-repo-path (jget (claim-spec (session-claim record)) "repo")))
         (head (and summary (jget summary "head"))))
    (if (and repo head (jget summary "pushed"))
        (let ((token (ignore-errors (gethash "git-github.com" (read-credentials)))))
          (handler-case
              (obj "status" (github-verdict (or (github-get (format nil "/repos/~A/commits/~A/status" repo head) token) (obj))
                                            (or (github-get (format nil "/repos/~A/commits/~A/check-runs" repo head) token) (obj)))
                   "head" head)
            (error (e) (obj "status" "unknown" "output" (princ-to-string e)))))
        (obj "status" "none"))))

(defun session-checks (name)
  "Session NAME's checks: its own (RUN-CHECK) and GitHub's."
  (let ((record (or (session-record name) (bad-request "no session ~A" name))))
    (obj "local" (or (session-check record) (obj "status" "not run"))
         "github" (github-checks name))))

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
