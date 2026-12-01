;;;; Missions: a goal with sessions working on it (docs/prd.md, Phase 2).
;;;;
;;;;   apiVersion: multigr8.gr8s.io/v1alpha1
;;;;   kind: Mission
;;;;   metadata: {name: flaky-tests, namespace: multigr8-agents}
;;;;   spec: {brief: Fix the flaky tests, strategy: parallel, items: [...],
;;;;          agent: claude, repo: https://github.com/o/r, hosts: [...], size: large}
;;;;
;;;; A session belongs to a mission by its label multigr8.gr8s.io/mission. The GUI
;;;; keeps every Mission it sees, as the browser groups sessions by them, and its
;;;; controller (multigr8-bl1.2) makes the sessions a mission asks for: one per item
;;;; (parallel), n on the brief (bestOf), one (solo), or one that plans and then one
;;;; per item of its plan (pipeline, recorded in status.plan), or one per item worked
;;;; through spec.parallel at a time (backlog, multigr8-str.3). It makes each once,
;;;; recording it in status.made, so a session the user deletes stays deleted, and it
;;;; deletes them with the mission. status.counts follows their states.

(in-package #:multigr8)

(defvar *missions* (make-hash-table :test 'equal)
  "The Missions last seen, by name.")

(defparameter +mission-max-items+ 200)

(defun missions-path (&optional name subresource)
  (format nil "~A~@[/~A~]"
          (group-path +agent-session-group+ +agent-session-version+ (sessions-namespace) "missions" name)
          subresource))

(defun mission-json (object)
  "What a browser is told of Mission OBJECT."
  (let ((spec (or (jget object "spec") (obj))))
    (obj "name" (object-name object)
         "brief" (or (jget spec "brief") "")
         "strategy" (or (jget spec "strategy") "solo")
         "items" (length (jlist spec "items"))
         "n" (or (jget spec "n") :null)
         "priority" (or (jget spec "priority") 0)
         "maxRunning" (or (jget spec "maxRunning") :null)
         "agent" (or (jget spec "agent") "claude")
         "repo" (or (jget spec "repo") "")
         "project" (or (repo-project (jget spec "repo")) :null)
         "created" (or (jget object "metadata" "creationTimestamp") "")
         "status" (or (jget object "status") (obj)))))

(defun missions-json ()
  (with-state
    (coerce (mapcar #'mission-json
                    (sort (alexandria:hash-table-values *missions*) #'string>
                          :key (lambda (m) (or (jget m "metadata" "creationTimestamp") ""))))
            'vector)))

(defparameter +plan-request+
  "Plan this work; don't do it yet. Write the plan to ~/work/.multigr8/plan.md as a
Markdown list, one item per line, each a piece of work another agent can do on its own,
in the order they should land. Then stop."
  "What a pipeline's plan session is asked for, after the brief.")

(defun parse-plan-items (text)
  "The items of the Markdown list in TEXT (- x, * x, 1. x), at most +MISSION-MAX-ITEMS+."
  (loop for line in (uiop:split-string text :separator '(#\Newline))
        for item = (let ((line (string-trim '(#\Space #\Tab #\Return) line)))
                     (cond ((and (> (length line) 2) (member (char line 0) '(#\- #\*)) (char= (char line 1) #\Space))
                            (subseq line 2))
                           ((let ((dot (position-if-not #'digit-char-p line)))
                              (and dot (plusp dot) (< (1+ dot) (length line))
                                   (member (char line dot) '(#\. #\)))
                                   (char= (char line (1+ dot)) #\Space)
                                   (subseq line (+ 2 dot)))))))
        for trimmed = (and item (string-trim " " item))
        when (and trimmed (plusp (length trimmed)))
          collect (truncate-string trimmed 2000) into items
        finally (return (subseq items 0 (min (length items) +mission-max-items+)))))

(defun mission-priority (mission)
  "MISSION's spec.priority, higher starting first; 0 without one."
  (let ((p (and mission (jget (with-state (gethash mission *missions*)) "spec" "priority"))))
    (if (integerp p) p 0)))

(defun mission-max-running (mission)
  "How many of MISSION's sessions may run at once: a backlog's spec.parallel (2 by
default), else spec.maxRunning; NIL, no limit."
  (let* ((spec (and mission (jget (with-state (gethash mission *missions*)) "spec")))
         (n (if (equal "backlog" (jget spec "strategy"))
                (or (jget spec "parallel") 2)
                (jget spec "maxRunning"))))
    (and (integerp n) (plusp n) n)))

(defun mission-sessions (object)
  "The sessions Mission OBJECT asks for, as (name . spec) pairs."
  (let* ((mission (object-name object))
         (spec (or (jget object "spec") (obj)))
         (brief (or (jget spec "brief") ""))
         (base (slug mission :max 40)))
    (flet ((session (name title prompt)
             (cons name (obj "agent" (or (jget spec "agent") "claude")
                             "repo" (or (jget spec "repo") "") "base" (or (jget spec "base") "")
                             "branch" "" "title" (truncate-string title 200) "prompt" prompt
                             "hosts" (or (jget spec "hosts") #()) "size" (or (jget spec "size") "")
                             "startAt" "" "mission" mission))))
      (let ((strategy (or (jget spec "strategy") "solo")))
        (cond ((equal strategy "parallel")
               (loop for item in (jlist spec "items")
                     for i from 1
                     collect (session (format nil "s-~A-~D" base i) item
                                      (format nil "~A~%~%~A" brief item))))
              ((equal strategy "pipeline")
               (let ((plan (jlist object "status" "plan")))
                 (cons (session (format nil "s-~A-plan" base) (format nil "Plan: ~A" brief)
                                (format nil "~A~%~%~A" brief +plan-request+))
                       (loop for item in plan
                             for i from 1
                             collect (session (format nil "s-~A-~D" base i) item
                                              (format nil "~A~%~%The plan:~%~{- ~A~%~}~%Your part: ~A"
                                                      brief plan item))))))
              ((equal strategy "backlog")
               (let ((items (jlist spec "items")))
                 (append (loop for item in items
                               for i from 1
                               collect (session (format nil "s-~A-~D" base i) item
                                                (format nil "~A~%~%~A" brief item)))
                         (loop for i in (jlist object "status" "retried")
                               for item = (and (integerp i) (nth (1- i) items))
                               when item
                                 collect (session (format nil "s-~A-~D-r" base i) (format nil "~A (retry)" item)
                                                  (format nil "~A~%~%~A~%~%An earlier try at this failed; ~
                                                               its workspace is session s-~A-~D." brief item base i))))))
              ((equal strategy "bestOf")
               (loop for i from 1 to (max 1 (min 20 (or (jget spec "n") 2)))
                     collect (session (format nil "s-~A-~D" base i) (format nil "~A (take ~D)" brief i) brief)))
              (t (list (session (format nil "s-~A" base) brief brief))))))))

(defun mission-session-names (mission)
  "The sessions the GUI knows of in MISSION."
  (with-state
    (loop for record being the hash-values of *sessions*
          for claim = (session-claim record)
          when (and claim (equal mission (annotation claim (note "mission"))))
            collect (session-name record))))

(defun reconcile-mission (type object)
  "Make the sessions OBJECT asks for that were never made; delete them with it."
  (let ((mission (object-name object)))
    (cond ((string= type "DELETED")
           (dolist (name (mission-session-names mission))
             (ignore-errors (delete-session name))))
          ((jget object "metadata" "deletionTimestamp"))
          (t
           (let ((made (jlist object "status" "made"))
                 (new '()))
             (loop for (name . spec) in (mission-sessions object)
                   unless (or (member name made :test #'equal) (get-claim name))
                     do (handler-case (progn (create-session spec :name name :owner object)
                                             (push name new))
                          (error (e) (log-warn "mission ~A: session ~A: ~A" mission name e))))
             (when new
               (kube-merge-patch (missions-path mission "status")
                                 (obj "status" (obj "made" (coerce (append made (nreverse new)) 'vector))))))))))

(defun mission-event (type object)
  (let ((name (object-name object)))
    (if (string= type "DELETED")
        (progn (with-state (remhash name *missions*))
               (publish "mission-removed" (obj "name" name)))
        (progn (with-state (setf (gethash name *missions*) object))
               (publish "mission" (mission-json object))))
    (handler-case (reconcile-mission type object)
      (error (e) (log-warn "mission ~A: ~A" name e)))))

(defun mission-counts (mission)
  "MISSION's sessions by state, as the GUI sees them."
  (let ((counts (obj)) (total 0))
    (with-state
      (loop for record being the hash-values of *sessions*
            for claim = (session-claim record)
            when (and claim (equal mission (annotation claim (note "mission"))))
              do (incf (gethash (session-state record) counts 0))
                 (incf total)))
    (values counts total)))

(defun advance-pipeline (object)
  "When pipeline OBJECT's plan session has finished and its plan isn't read yet, read
.multigr8/plan.md into status.plan, whose items the controller then makes sessions
for; a plan with no items is refused, on status.refused."
  (let* ((mission (object-name object))
         (plan-session (format nil "s-~A-plan" (slug mission :max 40)))
         (record (session-record plan-session)))
    (when (and (equal "pipeline" (jget object "spec" "strategy"))
               (null (jlist object "status" "plan"))
               (null (jget object "status" "refused"))
               record (equal "finished" (session-state record)))
      (let* ((text (ignore-errors (exec-run (sessions-namespace) plan-session "agent"
                                            '("sh" "-c" "cat ~/work/.multigr8/plan.md 2>/dev/null"))))
             (items (parse-plan-items (or text ""))))
        (log-info "mission ~A: the plan has ~D items" mission (length items))
        (kube-merge-patch (missions-path mission "status")
                          (obj "status" (if items
                                            (obj "plan" (coerce items 'vector))
                                            (obj "refused" "the plan session wrote no plan items to .multigr8/plan.md"))))))))

(defun backlog-index (name base)
  "Session NAME's item number in backlog BASE, and whether it is the item's retry."
  (let ((prefix (format nil "s-~A-" base)))
    (when (and (> (length name) (length prefix)) (string= prefix name :end2 (length prefix)))
      (let* ((rest (subseq name (length prefix)))
             (retry (and (> (length rest) 2) (string= "-r" rest :start2 (- (length rest) 2))))
             (digits (if retry (subseq rest 0 (- (length rest) 2)) rest)))
        (and (plusp (length digits)) (every #'digit-char-p digits)
             (values (parse-integer digits) retry))))))

(defun backlog-step (base states retried parked)
  "What backlog BASE does next, given its sessions' STATES ((name . state)...) and
the item numbers RETRIED and PARKED so far: (values sessions-to-stop retried parked).
A finished session is stopped, freeing its slot for the next; a failed one is
stopped and retried once, and a failed retry parks its item."
  (let ((stops '()) (retried (copy-list retried)) (parked (copy-list parked)))
    (loop for (name . state) in states
          do (multiple-value-bind (index retry) (backlog-index name base)
               (when index
                 (cond ((equal state "finished") (push name stops))
                       ((equal state "failed")
                        (push name stops)
                        (if retry (pushnew index parked) (pushnew index retried)))))))
    (values (nreverse stops) retried parked)))

(defun advance-backlog (object)
  "Move backlog OBJECT on (BACKLOG-STEP): stop what finished or failed, and record
retries and parked items on its status; the controller makes the retries."
  (let* ((mission (object-name object))
         (base (slug mission :max 40))
         (states (with-state
                   (loop for record being the hash-values of *sessions*
                         for claim = (session-claim record)
                         when (and claim (equal mission (annotation claim (note "mission"))))
                           collect (cons (session-name record) (session-state record)))))
         (old-retried (jlist object "status" "retried"))
         (old-parked (jlist object "status" "parked")))
    (multiple-value-bind (stops retried parked)
        (backlog-step base states old-retried
                      (loop for item in old-parked
                            for i = (position item (jlist object "spec" "items") :test #'equal)
                            when i collect (1+ i)))
      (dolist (name stops)
        (log-info "mission ~A: ~A is done; stopping it for the next" mission name)
        (ignore-errors (stop-session name)))
      (unless (and (= (length retried) (length old-retried)) (= (length parked) (length old-parked)))
        (kube-merge-patch (missions-path mission "status")
                          (obj "status" (obj "retried" (coerce (sort retried #'<) 'vector)
                                             "parked" (coerce (loop for i in (sort parked #'<)
                                                                    collect (nth (1- i) (jlist object "spec" "items")))
                                                              'vector))))))))

(defun report-dirty-missions ()
  "Write status.counts of each mission a session change touched since the last time,
and move pipelines on."
  (dolist (mission (take-dirty-missions))
    (let ((object (with-state (gethash mission *missions*))))
      (when object
        (handler-case (advance-pipeline object)
          (error (e) (log-warn "mission ~A plan: ~A" mission e)))
        (when (equal "backlog" (jget object "spec" "strategy"))
          (handler-case (advance-backlog object)
            (error (e) (log-warn "mission ~A backlog: ~A" mission e))))
        (multiple-value-bind (counts total) (mission-counts mission)
          (handler-case
              (kube-merge-patch (missions-path mission "status")
                                (obj "status" (obj "counts" counts "sessions" total
                                                   "observedGeneration" (or (jget object "metadata" "generation") 0))))
            (error (e) (log-warn "mission ~A status: ~A" mission e))))))))

(defun report-missions-loop ()
  "Every second, the counts of missions whose sessions changed: within 2 s of a change."
  (loop while *running*
        do (handler-case (report-dirty-missions)
             (error (e) (log-warn "missions: ~A" e)))
           (sleep 1)))

(defun reset-missions (items)
  "After a relist, forget Missions that are gone."
  (let ((names (mapcar #'object-name items)))
    (with-state
      (loop for name in (alexandria:hash-table-keys *missions*)
            unless (member name names :test #'equal)
              do (remhash name *missions*)))))

(defun watch-missions ()
  "Follow Missions, if the resource is installed."
  (loop while *running*
        do (handler-case
               (progn
                 (kube-request "GET" (missions-path) :query '(("limit" . "1")))
                 (list-and-watch (missions-path) #'mission-event
                                 :running (lambda () *running*) :on-resync #'reset-missions))
             (kube-error (e)
               (if (member (kube-error-status e) '(403 404))
                   (progn (log-info "Missions off: ~A" (kube-error-message e))
                          (return))
                   (progn (log-warn "Missions: ~A" e) (sleep 10)))))))

;;; Best of N: keeping one (multigr8-5co.4)

(defparameter *discard-seconds* (* 24 3600)
  "How long a discarded session's workspace is kept before it is deleted
(MULTIGR8_DISCARD_HOURS).")

(defun discard-due-p (claim now)
  "True when CLAIM's session was discarded more than *DISCARD-SECONDS* before NOW."
  (let ((at (annotation claim (note "discarded"))))
    (and at (plusp (length at))
         (let ((time (parse-iso-time at))) (and time (> (- now time) *discard-seconds*))))))

(defun keep-mission-session (mission keep)
  "Of best-of-N MISSION's sessions, keep KEEP: stop the others now and mark them
discarded; housekeeping deletes them after *DISCARD-SECONDS*."
  (let ((names (mission-session-names mission)))
    (unless (member keep names :test #'equal) (bad-request "~A isn't one of ~A's sessions" keep mission))
    (dolist (name (remove keep names :test #'equal))
      (ignore-errors (stop-session name))
      (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                        (obj "metadata" (obj "annotations" (obj (note "discarded") (iso-time))))))
    (ignore-errors (kube-merge-patch (missions-path mission "status") (obj "status" (obj "kept" keep))))
    (obj "kept" keep "discarded" (coerce (remove keep names :test #'equal) 'vector))))

(defun delete-discarded-sessions ()
  "Delete sessions discarded more than *DISCARD-SECONDS* ago (from housekeeping)."
  (let ((now (get-universal-time)))
    (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
      (let ((claim (session-claim record)))
        (when (and claim (discard-due-p claim now))
          (log-info "session ~A: discarded a while ago; deleting it" (session-name record))
          (ignore-errors (delete-session (session-name record))))))))

;;; Making one (the New mission dialog, multigr8-bl1.6)

(defparameter +mission-strategies+ '("parallel" "backlog" "bestOf" "pipeline" "solo"))

(defun validate-mission (spec)
  "Check a new mission's SPEC (a JSON object from the dialog); signal BAD-REQUEST.
What each of its sessions runs with is checked as a session's is."
  (let ((brief (or (jget spec "brief") ""))
        (strategy (or (jget spec "strategy") "solo"))
        (items (jlist spec "items")))
    (when (string= (string-trim " " brief) "") (bad-request "a mission needs a brief"))
    (when (> (length brief) 20000) (bad-request "the brief is too long"))
    (unless (member strategy +mission-strategies+ :test #'equal)
      (bad-request "the strategy must be one of ~{~A~^, ~}" +mission-strategies+))
    (when (> (length items) +mission-max-items+)
      (bad-request "a mission has at most ~D items" +mission-max-items+))
    (unless (every (lambda (item) (and (stringp item) (< 0 (length item) 2001))) items)
      (bad-request "each item must be a line of text"))
    (when (and (member strategy '("parallel" "backlog") :test #'equal) (null items))
      (bad-request "a ~A mission needs items, one session each" strategy))
    (let ((parallel (jget spec "parallel")))
      (unless (or (null parallel) (and (integerp parallel) (<= 1 parallel 50)))
        (bad-request "working at once is a whole number from 1 to 50")))
    (let ((priority (jget spec "priority")))
      (unless (or (null priority) (and (integerp priority) (<= -100 priority 100)))
        (bad-request "priority is a whole number from -100 to 100")))
    (let ((cap (jget spec "maxRunning")))
      (unless (or (null cap) (and (integerp cap) (<= 1 cap 200)))
        (bad-request "at most running is a whole number from 1 to 200")))
    (when (equal strategy "bestOf")
      (let ((n (jget spec "n")))
        (unless (and (integerp n) (<= 1 n 20)) (bad-request "best of n needs n from 1 to 20"))))
    (validate-spec (obj "agent" (jget spec "agent") "repo" (or (jget spec "repo") "")
                        "hosts" (or (jget spec "hosts") #()) "size" (jget spec "size")))
    spec))

(defun mission-object (name spec)
  "The Mission NAME for checked SPEC."
  (obj "apiVersion" (format nil "~A/~A" +agent-session-group+ +agent-session-version+) "kind" "Mission"
       "metadata" (obj "name" name)
       "spec" (obj "brief" (jget spec "brief") "strategy" (or (jget spec "strategy") "solo")
                   "items" (coerce (jlist spec "items") 'vector)
                   "n" (if (equal (jget spec "strategy") "bestOf") (jget spec "n") :omit)
                   "priority" (or (jget spec "priority") :omit)
                   "maxRunning" (or (jget spec "maxRunning") :omit)
                   "parallel" (if (equal (jget spec "strategy") "backlog") (or (jget spec "parallel") 2) :omit)
                   "agent" (jget spec "agent") "repo" (or (jget spec "repo") "") "base" (or (jget spec "base") "")
                   "hosts" (or (jget spec "hosts") #())
                   "size" (let ((size (jget spec "size"))) (if (member size '(nil "" "standard") :test #'equal) "" size)))))

(defun create-mission (spec)
  "Make a mission from SPEC; its name. Its controller makes the sessions."
  (validate-mission spec)
  (let ((name (format nil "~A-~A" (or (let ((s (slug (jget spec "brief") :max 30))) (and (plusp (length s)) s))
                                      "mission")
                      (random-suffix))))
    (kube-request "POST" (missions-path) :body (mission-object name spec))
    name))

;;; Items from GitHub issues

(defun github-issues-url (repo label)
  "The GitHub API's open issues of REPO (OWNER/NAME) with LABEL, or NIL for a bad REPO."
  (when (and (stringp repo) (github-repo-name-p repo))
    (format nil "https://api.github.com/repos/~A/issues?~A" repo
            (query-string (append '(("state" . "open") ("per_page" . "100"))
                                  (and label (plusp (length label)) `(("labels" . ,label))))))))

(defun github-repo-name-p (repo)
  "True for OWNER/NAME of letters, digits, dot, dash and underscore."
  (let ((parts (split-sequence:split-sequence #\/ repo)))
    (and (= 2 (length parts))
         (every (lambda (part)
                  (and (plusp (length part))
                       (every (lambda (c) (or (alphanumericp c) (find c ".-_"))) part)))
                parts))))

(defun github-issue-items (issues)
  "Items, #NUMBER TITLE, from the GitHub API's ISSUES, pull requests left out."
  (loop for issue in (if (vectorp issues) (coerce issues 'list) issues)
        unless (jget issue "pull_request")
          collect (format nil "#~D ~A" (jget issue "number") (jget issue "title"))))

(defun github-issues (repo label)
  "Open issues of REPO with LABEL, as items; with the operator's GitHub token when
the credentials Secret has one (git-github.com)."
  (let ((url (or (github-issues-url repo label) (bad-request "the repository must be OWNER/NAME")))
        (token (ignore-errors (gethash "git-github.com" (read-credentials)))))
    (multiple-value-bind (status headers body)
        (http-request "GET" url :headers (append '(("Accept" . "application/vnd.github+json")
                                                    ("User-Agent" . "multigr8"))
                                                  (and token `(("Authorization" . ,(format nil "Bearer ~A" token))))))
      (declare (ignore headers))
      (unless (= status 200) (bad-request "GitHub answered ~D for ~A" status repo))
      (github-issue-items (parse-json (from-utf8 body))))))
