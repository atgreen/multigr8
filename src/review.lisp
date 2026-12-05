;;;; Review: what a session changed, pushing its branch, and where it went on
;;;; the network.

(in-package #:multigr8)

(defparameter +review-script+
  "set -e
cd ~/work 2>/dev/null || { echo '@@nowork'; exit 0; }
# A workspace without Git has no changes to show; its files, then (multigr8-4bv).
if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo '@@nogit'
  echo '@@files'
  find . -path '*/.*' -prune -o -type f -print | sed 's|^\\./||' | sort | head -500
  exit 0
fi
base=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || true)
if [ -n \"$base\" ]; then from=$(git merge-base \"$base\" HEAD); else from=$(git rev-list --max-parents=0 HEAD | tail -1); fi
echo \"@@branch $(git branch --show-current)\"
echo \"@@base ${base:-none} $from\"
# What a push would send, and where (multigr8-tpo).
if git rev-parse '@{u}' >/dev/null 2>&1; then echo \"@@ahead $(git rev-list --count '@{u}..HEAD')\"
else echo \"@@ahead $(git rev-list --count \"$from..HEAD\")\"; fi
echo \"@@remote $(git remote get-url origin 2>/dev/null || echo none)\"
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
  (with-session-cluster (name)
    (unless (and (get-pod name) (equal (jget (get-pod name) "status" "phase") "Running"))
      (bad-request "start the session to review it"))
    (multiple-value-bind (out failure)
        (exec-run (sessions-namespace) name "agent" (list "sh" "-c" +review-script+))
      (when failure (bad-request "git: ~A" (truncate-string (concatenate 'string out failure) 500)))
      (let ((sections (split-sections out)))
        (when (gethash "remote" sections)
          (setf (gethash "remote" sections) (or (public-remote (gethash "remote" sections)) "none")))
        sections))))

(defparameter +summary-script+
  "cd ~/work 2>/dev/null || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || { echo nogit; exit 0; }
base=$(git rev-parse --abbrev-ref origin/HEAD 2>/dev/null || true)
if [ -n \"$base\" ]; then from=$(git merge-base \"$base\" HEAD); else from=$(git rev-list --max-parents=0 HEAD | tail -1); fi
echo \"branch $(git branch --show-current)\"
echo \"commits $(git rev-list --count \"$from..HEAD\")\"
echo \"upstream $(git rev-list --count '@{u}..HEAD' 2>/dev/null || echo none)\"
echo \"head $(git rev-parse HEAD)\"
echo \"remote $(git remote get-url origin 2>/dev/null || echo none)\"
git -c core.quotepath=off diff --numstat \"$from\" | sed 's/^/file /'
git ls-files --others --exclude-standard | head -200 | sed 's/^/new /'
"
  "What a session changed, in lines PARSE-SUMMARY reads: its branch, commits since the
default branch, how many of them aren't pushed, and each file with lines added and
removed, untracked ones too.")

(defun public-remote (url)
  "URL without any credentials in it, or NIL for none."
  (unless (or (null url) (member url '("" "none") :test #'equal))
    (let ((scheme (search "://" url)))
      (if scheme
          (let* ((host (+ scheme 3))
                 (at (position #\@ url :start host))
                 (slash (position #\/ url :start host)))
            (if (and at (or (null slash) (< at slash)))
                (concatenate 'string (subseq url 0 host) (subseq url (1+ at)))
                url))
          url))))

(defun parse-summary (text)
  "A summary object from +SUMMARY-SCRIPT+'s TEXT."
  (let ((branch "") (head nil) (commits 0) (unpushed nil) (files '()) (insertions 0) (deletions 0) (git t)
        (remote nil))
    (dolist (line (split-sequence:split-sequence #\Newline text))
      ;; file ADDED<tab>REMOVED<tab>PATH, as git diff --numstat prints it after the prefix.
      (let ((fields (and (starts-with-p "file " line) (split-sequence:split-sequence #\Tab (subseq line 5)))))
        (cond ((equal line "nogit") (setf git nil))
              ((starts-with-p "branch " line) (setf branch (subseq line 7)))
              ((starts-with-p "head " line) (setf head (subseq line 5)))
              ((starts-with-p "remote " line) (setf remote (public-remote (subseq line 7))))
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
    (obj "git" git "branch" branch "head" (or head :null) "commits" commits
         "pushed" (and unpushed t) "unpushed" (or unpushed :null)
         ;; What a push would send: past the upstream, else past the default branch.
         "toPush" (if git (or unpushed commits) 0) "remote" (or remote :null)
         "insertions" insertions "deletions" deletions
         "files" (coerce (nreverse files) 'vector))))

(defun session-summary (name &key max-age)
  "What session NAME changed (PARSE-SUMMARY), kept until its state changes, or when
MAX-AGE is given, until it is older than that many seconds whatever the state;
asked of its Pod only when it runs, and by one caller at a time."
  (let* ((record (or (session-record name) (bad-request "no session ~A" name))))
    (flet ((cached ()
             (let ((key (format nil "~A|~A" (session-state record) (session-since record))))
               (and (session-summary-cache record)
                    (or (equal key (session-summary-key record))
                        (and max-age (< (- (get-universal-time) (session-summary-time record)) max-age)))
                    (session-summary-cache record)))))
      (or (cached)
          (bt:with-lock-held ((session-summary-lock record))
            ;; Another caller may have read it while this one waited.
            (or (cached) (read-summary name record)))))))

(defun read-summary (name record)
  "Ask session NAME's git what it changed, and keep that on RECORD."
  (with-session-cluster (name)
    (let ((key (format nil "~A|~A" (session-state record) (session-since record))))
      (unless (equal "Running" (jget (session-pod record) "status" "phase"))
        (return-from read-summary (or (session-summary-cache record)
                                      (bad-request "start the session to see what it changed"))))
      (multiple-value-bind (out failure)
          (exec-run (sessions-namespace) name "agent" (list "sh" "-c" +summary-script+))
        (when failure (bad-request "git: ~A" (truncate-string (format nil "~A ~A" out failure) 300)))
        (let ((summary (parse-summary out)))
          (with-state (setf (session-summary-cache record) summary
                            (session-summary-key record) key
                            (session-summary-time record) (get-universal-time)))
          summary)))))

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
  (with-session-cluster (name)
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
      (session-check record))))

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

(defun github-api () (or (uiop:getenv "MULTIGR8_GITHUB_API") "https://api.github.com"))

(defun github-token ()
  "The operator's GitHub token: MULTIGR8_GITHUB_TOKEN, or git-github.com in the
credentials Secret; NIL without one. Sessions never hold it."
  (or (let ((token (uiop:getenv "MULTIGR8_GITHUB_TOKEN"))) (and token (plusp (length token)) token))
      (ignore-errors (gethash "git-github.com" (read-credentials)))))

(defun github-call (method path token &optional body)
  "Call GitHub's API: (values status parsed-body)."
  (multiple-value-bind (status headers response)
      (http-request method (format nil "~A~A" (github-api) path)
                    :headers (append '(("Accept" . "application/vnd.github+json") ("User-Agent" . "multigr8"))
                                     (and body '(("Content-Type" . "application/json")))
                                     (and token `(("Authorization" . ,(format nil "Bearer ~A" token)))))
                    :body (and body (to-json body)))
    (declare (ignore headers))
    (values status (and (plusp (length response)) (ignore-errors (parse-json (from-utf8 response)))))))

(defun github-get (path token)
  (multiple-value-bind (status body) (github-call "GET" path token)
    (and (= status 200) body)))

(defun github-checks (name)
  "GitHub's verdict on session NAME's pushed head, or none when it isn't pushed to GitHub."
  (let* ((summary (ignore-errors (session-summary name)))
         (record (session-record name))
         (repo (github-repo-path (jget (claim-spec (session-claim record)) "repo")))
         (head (and summary (jget summary "head"))))
    (if (and repo head (jget summary "pushed"))
        (let ((token (github-token)))
          (handler-case
              (obj "status" (github-verdict (or (github-get (format nil "/repos/~A/commits/~A/status" repo head) token) (obj))
                                            (or (github-get (format nil "/repos/~A/commits/~A/check-runs" repo head) token) (obj)))
                   "head" head)
            (error (e) (obj "status" "unknown" "output" (princ-to-string e)))))
        (obj "status" "none"))))

(defun pr-request (title head base brief summary)
  "GitHub's request for a pull request of HEAD into BASE: TITLE, and a body of the
session's BRIEF and the files its SUMMARY lists."
  (obj "title" title "head" head "base" base
       "body" (format nil "~A~%~%Changed:~%~{- `~A`~%~}~%Made by a multigr8 session."
                      (or brief "")
                      (map 'list (lambda (file) (jget file "path")) (jget summary "files")))))

(defun merge-request () (obj "merge_method" "squash"))

(defun checks-allow-merge-p (checks)
  "True when CHECKS let a pull request merge: GitHub's passed, and the session's own
didn't fail and isn't still running."
  (and (equal "passed" (jget checks "github" "status"))
       (not (member (jget checks "local" "status") '("failed" "running") :test #'equal))))

(defun session-github (name)
  "Session NAME's GitHub repository (OWNER/NAME) and the operator's token; BAD-REQUEST
without either."
  (let* ((record (or (session-record name) (bad-request "no session ~A" name)))
         (repo (or (github-repo-path (jget (claim-spec (session-claim record)) "repo"))
                   (bad-request "~A isn't from a GitHub repository" name)))
         (token (or (github-token)
                    (bad-request "no GitHub token: set git-github.com in the credentials Secret"))))
    (values repo token record)))

(defun open-pr (name)
  "Open a pull request of session NAME's pushed branch; its number and URL, kept on
the session's claim."
  (with-session-cluster (name)
    (multiple-value-bind (repo token record) (session-github name)
      (let* ((summary (session-summary name))
             (spec (claim-spec (session-claim record))))
        (unless (and (jget summary "pushed") (eql 0 (jget summary "unpushed")))
          (bad-request "push ~A's branch first" name))
        (let ((base (or (let ((base (jget spec "base"))) (and (plusp (length base)) base))
                        (jget (github-get (format nil "/repos/~A" repo) token) "default_branch")
                        "main")))
          (multiple-value-bind (status body)
              (github-call "POST" (format nil "/repos/~A/pulls" repo) token
                           (pr-request (let ((title (jget spec "title"))) (if (plusp (length title)) title (jget summary "branch")))
                                       (jget summary "branch") base (jget spec "prompt") summary))
            (unless (= status 201)
              (bad-request "GitHub refused the pull request (~D): ~A" status (or (jget body "message") "")))
            (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                              (obj "metadata" (obj "annotations" (obj (note "pr") (jget body "html_url")
                                                                      (note "pr-number") (princ-to-string (jget body "number"))))))
            (obj "number" (jget body "number") "url" (jget body "html_url"))))))))

(defun merge-pr (name)
  "Squash-merge session NAME's pull request, when its checks allow it."
  (with-session-cluster (name)
    (multiple-value-bind (repo token record) (session-github name)
      (let ((number (or (annotation (session-claim record) (note "pr-number"))
                        (bad-request "open a pull request for ~A first" name)))
            (checks (session-checks name)))
        (unless (checks-allow-merge-p checks)
          (bad-request "checks haven't passed: own ~A, GitHub ~A"
                       (jget checks "local" "status") (jget checks "github" "status")))
        (multiple-value-bind (status body)
            (github-call "PUT" (format nil "/repos/~A/pulls/~A/merge" repo number) token (merge-request))
          (unless (= status 200)
            (bad-request "GitHub refused the merge (~D): ~A" status (or (jget body "message") "")))
          (obj "merged" t "sha" (or (jget body "sha") :null)))))))

(defun session-checks (name)
  "Session NAME's checks: its own (RUN-CHECK) and GitHub's."
  (let ((record (or (session-record name) (bad-request "no session ~A" name))))
    (obj "local" (or (session-check record) (obj "status" "not run"))
         "github" (github-checks name))))

(defun overlaps-with (name changed)
  "The sessions in CHANGED, an alist of session to files it changed, that changed a
file NAME did too, each as (session file...)."
  (let ((mine (cdr (assoc name changed :test #'equal))))
    (loop for (other . files) in changed
          for both = (intersection files mine :test #'equal)
          unless (or (equal other name) (null both))
            collect (cons other (sort (copy-list both) #'string<)))))

(defun session-overlaps (name)
  "Sessions in flight in NAME's project that changed a file it changed too
(multigr8-5co.5): each {session, title, files}, from their summaries, asked of each
running session's git only when its state has changed since the last time."
  (let* ((record (or (session-record name) (bad-request "no session ~A" name)))
         (project (repo-project (jget (claim-spec (session-claim record)) "repo")))
         (peers (and project
                     (with-state
                       (loop for r being the hash-values of *sessions*
                             for claim = (session-claim r)
                             when (and claim (equal project (repo-project (jget (claim-spec claim) "repo")))
                                       (or (equal (session-name r) name)
                                           (equal "Running" (jget (session-pod r) "status" "phase"))))
                               collect (session-name r)))))
         (changed (loop for peer in peers
                        ;; A peer's changes from the last two minutes will do for a radar.
                        for summary = (ignore-errors (session-summary peer :max-age 120))
                        when summary
                          collect (cons peer (map 'list (lambda (f) (jget f "path")) (jget summary "files"))))))
    (coerce (loop for (other . files) in (overlaps-with name changed)
                  collect (obj "session" other
                               "title" (or (let ((r (session-record other)))
                                             (and r (let ((title (jget (claim-spec (session-claim r)) "title")))
                                                      (and (plusp (length title)) title))))
                                           other)
                               "files" (coerce files 'vector)))
            'vector)))

(defun push-branch (name)
  "Push the session's branch to its remote; git's output."
  (with-session-cluster (name)
    (multiple-value-bind (out failure)
        (exec-run (sessions-namespace) name "agent"
                  (list "sh" "-c" "cd ~/work && git push --porcelain -u origin HEAD 2>&1"))
      (obj "ok" (null failure) "output" out))))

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
       ;; A packet flow, with no host or request, names its peer (multigr8-dvt).
       "address" (or (jget flow "destination" "ip") (jget flow "peerAddress") (jget flow "peer") :null)
       "port" (or (jget flow "destination" "port") (jget flow "peerPort") :null)
       "protocol" (or (jget flow "protocol") :null)
       "direction" (or (jget flow "direction") :null)
       "method" (or (jget flow "l7" "method") :null)
       "path" (or (jget flow "l7" "path") :null)
       ;; gr8s names a request's HTTP status code; 0 when it had no answer.
       "status" (let ((code (or (jget flow "l7" "code") (jget flow "l7" "status"))))
                  (if (and (integerp code) (plusp code)) code :null))
       "reason" (or (jget flow "reason") (jget flow "dropReason") :null)
       "program" (or (jget flow "program") (jget flow "binary") :null)))

(defun record-flow (name flow)
  (record-history-line name (to-json (summarize-flow flow))))

(defun record-history-line (name line)
  "Keep LINE, JSON, in session NAME's history, and in its file in the store."
  (progn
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

;;; The audit log (multigr8-uuz.2): every action on a session, by the operator or
;;; by the GUI itself, as a Kubernetes Event on its claim, a line on its timeline,
;;; and a line in the history store, which outlasts the cluster's events.

(defun audit-reason (action)
  "ACTION (approve-host) as an Event reason (ApproveHost)."
  (remove #\- (string-capitalize action)))

(defun audit-event (name namespace action detail user now)
  "The Event saying USER did ACTION to session NAME's claim at NOW."
  (obj "apiVersion" "v1" "kind" "Event"
       "metadata" (obj "generateName" (format nil "~A." name) "namespace" namespace)
       "involvedObject" (obj "apiVersion" "v1" "kind" "PersistentVolumeClaim" "name" name "namespace" namespace)
       "reason" (audit-reason action)
       "message" (format nil "~A: ~A" user detail)
       "type" "Normal"
       "source" (obj "component" "multigr8")
       "firstTimestamp" (iso-time now) "lastTimestamp" (iso-time now) "count" 1))

(defun audit (name action detail &key (user "multigr8"))
  "Record that USER did ACTION to session NAME, described by DETAIL."
  (with-session-cluster (name)
    (let ((now (get-universal-time)))
      (let ((record (session-record name)))
        (when record (timeline-add record "action" (format nil "~A: ~A" user detail))))
      (record-history-line name (to-json (obj "time" (iso-time now) "type" "audit" "action" action
                                              "user" user "detail" detail)))
      (spawn "audit"
             (lambda ()
               (handler-case
                   (kube-request "POST" (ns-path (sessions-namespace) "events")
                                 :body (audit-event name (sessions-namespace) action detail user now))
                 (error (e) (log-warn "audit ~A ~A: ~A" name action e))))))))
