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

(defparameter +keep-sessions-annotation+ "multigr8.gr8s.io/keep-sessions"
  "On a Mission being deleted: its sessions stay, as plain sessions.")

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
         "schedule" (or (jget spec "schedule") :null)
         "maxRunning" (or (jget spec "maxRunning") :null)
         "agent" (or (jget spec "agent") "claude")
         "repo" (or (jget spec "repo") "")
         "project" (or (repo-project (jget spec "repo")) :null)
         "created" (or (jget object "metadata" "creationTimestamp") "")
         "spend" (mission-spend (object-name object))
         "usageCeiling" (or (jget spec "usageCeiling") :null)
         "hold" (or (jget spec "hold") :null)
         ;; Its work items: each session it asks for, by title, made or not (multigr8-dmy.9).
         "work" (coerce (loop for (name . session) in (ignore-errors (mission-sessions object))
                              collect (obj "session" name "title" (jget session "title")))
                        'vector)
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
  "The sessions Mission OBJECT asks for, as (name . spec) pairs: its strategy's, or
for a scheduled mission, its strategy's once per run in status.runs, the run's
stamp in their names and titles."
  (if (plusp (length (or (jget object "spec" "schedule") "")))
      (loop for run in (jlist object "status" "runs")
            append (loop for (name . spec) in (strategy-sessions object (format nil "~A-~A" (slug (object-name object) :max 40) run))
                         do (setf (gethash "title" spec) (truncate-string (format nil "~A (~A)" (jget spec "title") run) 200))
                         collect (cons name spec)))
      (strategy-sessions object (slug (object-name object) :max 40))))

(defun strategy-sessions (object base)
  "The sessions Mission OBJECT's strategy asks for, named s-BASE...."
  (let* ((mission (object-name object))
         (spec (or (jget object "spec") (obj)))
         (brief (or (jget spec "brief") "")))
    (flet ((session (name title prompt)
             (cons name (obj "agent" (or (jget spec "agent") "claude")
                             "repo" (or (jget spec "repo") "") "base" (or (jget spec "base") "")
                             "branch" "" "title" (truncate-string title 200) "prompt" prompt
                             "hosts" (or (jget spec "hosts") #()) "size" (or (jget spec "size") "")
                             "image" (or (jget spec "image") "")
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
           ;; Its sessions as the API has them, not as this GUI last saw them: deleted,
           ;; or let go when it was deleted keeping them (multigr8-lck.6).
           (let ((keep (equal "true" (jget object "metadata" "annotations" +keep-sessions-annotation+))))
             (dolist (claim (mission-claims mission))
               (if keep
                   (ignore-errors (release-mission-session (object-name claim)))
                   (ignore-errors (delete-session (object-name claim)))))))
          ((jget object "metadata" "deletionTimestamp"))
          ;; Paused, stopped or archived, it makes nothing new (multigr8-lck.1).
          ((or (mission-hold object) (jget object "spec" "archived")
               (jget object "metadata" "annotations" +keep-sessions-annotation+)))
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
               (mark-mission-dirty name)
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
      (let* ((text (ignore-errors (with-session-cluster (plan-session)
                                    (exec-run (sessions-namespace) plan-session "agent"
                                              '("sh" "-c" "cat ~/work/.multigr8/plan.md 2>/dev/null")))))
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
        (ignore-errors (stop-session name))
        (audit name "stop" (format nil "stopped it, done, to make room in backlog ~A" mission)))
      (unless (and (= (length retried) (length old-retried)) (= (length parked) (length old-parked)))
        (kube-merge-patch (missions-path mission "status")
                          (obj "status" (obj "retried" (coerce (sort retried #'<) 'vector)
                                             "parked" (coerce (loop for i in (sort parked #'<)
                                                                    collect (nth (1- i) (jlist object "spec" "items")))
                                                              'vector))))))))

;;; Scheduled missions (multigr8-str.4): spec.schedule, cron in UTC.

(defun parse-cron-field (text low high)
  "The values cron field TEXT allows, from LOW to HIGH; NIL when malformed."
  (ignore-errors
   (let ((values '()))
     (dolist (part (uiop:split-string text :separator ",") (sort (remove-duplicates values) #'<))
       (let* ((slash (position #\/ part))
              (range (subseq part 0 slash))
              (step (if slash (parse-integer part :start (1+ slash)) 1))
              (dash (position #\- range)))
         (multiple-value-bind (from to)
             (cond ((string= range "*") (values low high))
                   (dash (values (parse-integer range :end dash) (parse-integer range :start (1+ dash))))
                   (t (let ((n (parse-integer range))) (values n (if slash high n)))))
           (unless (and (plusp step) (<= low from to high)) (return nil))
           (loop for v from from to to by step do (push v values))))))))

(defun parse-cron (text)
  "Cron TEXT (minute hour day-of-month month day-of-week) as a list of the values
each field allows, and whether day of month and day of week were each given; NIL
when it isn't one."
  (let ((fields (remove "" (uiop:split-string (or text "") :separator '(#\Space #\Tab)) :test #'string=)))
    (when (= 5 (length fields))
      (let ((parsed (loop for field in fields
                          for (low high) in '((0 59) (0 23) (1 31) (1 12) (0 7))
                          collect (parse-cron-field field low high))))
        (when (every #'identity parsed)
          ;; Sunday is 0 or 7.
          (setf (fifth parsed) (remove-duplicates (substitute 0 7 (fifth parsed))))
          (append parsed (list (string/= (third fields) "*") (string/= (fifth fields) "*"))))))))

(defun cron-next (cron after)
  "The first minute, in UTC, after universal time AFTER that CRON allows; NIL
within no year."
  (destructuring-bind (minutes hours days months weekdays day-given weekday-given) cron
    (let ((time (* 60 (1+ (floor after 60))))
          (limit (+ after (* 400 24 3600))))
      (loop while (< time limit)
            do (multiple-value-bind (s mi h d mo y dow) (decode-universal-time time 0)
                 (declare (ignore s))
                 (let ((day-ok (let ((by-day (member d days))
                                     (by-weekday (member (mod (1+ dow) 7) weekdays)))
                                 ;; Both given: either will do, as cron has it.
                                 (if (and day-given weekday-given) (or by-day by-weekday) (and by-day by-weekday)))))
                   (cond ((not (and (member mo months) day-ok))
                          (setf time (+ (encode-universal-time 0 0 0 d mo y 0) (* 24 3600))))
                         ((not (member h hours))
                          (setf time (+ (encode-universal-time 0 0 h d mo y 0) 3600)))
                         ((not (member mi minutes)) (incf time 60))
                         (t (return time)))))))))

(defun run-stamp (time)
  (multiple-value-bind (s mi h d mo y) (decode-universal-time time 0)
    (declare (ignore s))
    (format nil "~4,'0D~2,'0D~2,'0D-~2,'0D~2,'0D" y mo d h mi)))

(defun mission-run-due (object now)
  "The stamp of scheduled OBJECT's run due by NOW, the latest of any missed; NIL
when none is."
  (let* ((cron (parse-cron (jget object "spec" "schedule")))
         (since (or (parse-iso-time (or (jget object "status" "lastRun") ""))
                    (parse-iso-time (or (jget object "metadata" "creationTimestamp") ""))
                    now)))
    (when cron
      (loop with due = nil
            for next = (cron-next cron since) then (cron-next cron next)
            repeat 100000
            while (and next (<= next now))
            do (setf due next)
            finally (return (and due (run-stamp due)))))))

(defun stamp-time (stamp)
  (encode-universal-time 0 (parse-integer stamp :start 11 :end 13) (parse-integer stamp :start 9 :end 11)
                         (parse-integer stamp :start 6 :end 8) (parse-integer stamp :start 4 :end 6)
                         (parse-integer stamp :end 4) 0))

(defun mission-on-schedule-p (object)
  "True when scheduled OBJECT takes its runs: not while it is going, paused, stopped
or archived, so none piles up to start when it comes back (multigr8-lck.6)."
  (and (plusp (length (or (jget object "spec" "schedule") "")))
       (not (jget object "metadata" "deletionTimestamp"))
       (not (mission-hold object))
       (not (jget object "spec" "archived"))))

(defun start-due-runs ()
  "Record a run on each scheduled mission whose time has come; the controller makes
its sessions. Only the last 50 runs are kept on the status."
  (let ((now (get-universal-time)))
    (dolist (object (with-state (alexandria:hash-table-values *missions*)))
      (let ((run (and (mission-on-schedule-p object) (mission-run-due object now))))
        (when run
          (let ((runs (append (jlist object "status" "runs") (list run))))
            (log-info "mission ~A: run ~A" (object-name object) run)
            (handler-case
                (kube-merge-patch (missions-path (object-name object) "status")
                                  (obj "status" (obj "lastRun" (iso-time (stamp-time run))
                                                     "runs" (coerce (last runs 50) 'vector))))
              (error (e) (log-warn "mission ~A schedule: ~A" (object-name object) e)))
            ;; Seen at once, so the next second doesn't run it again.
            (with-state (setf (gethash "lastRun" (or (jget object "status")
                                                     (setf (gethash "status" object) (obj))))
                              (iso-time (stamp-time run))))))))))

;;; Usage ceilings (multigr8-6lz.2): spec.usageCeiling, a percent of the 5-hour
;;; window, lower than the GUI's own, at which the mission's sessions wait.

(defun mission-usage-ceiling (mission)
  (let ((spec (and mission (jget (with-state (gethash mission *missions*)) "spec"))))
    (jget spec "usageCeiling")))

(defun mission-ceiling (mission)
  "The ceiling MISSION's sessions wait at; the GUI's own without a mission."
  (effective-ceiling (and mission (plusp (length mission)) (mission-usage-ceiling mission))))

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
          ;; A merge patch only adds and changes keys: a state its sessions left goes as null.
          (let ((patch (obj)))
            (loop for state being the hash-keys of (or (jget object "status" "counts") (obj))
                  do (setf (gethash state patch) :null))
            (maphash (lambda (state n) (setf (gethash state patch) n)) counts)
            (multiple-value-bind (phase reason)
                (mission-phase object (alexandria:hash-table-alist counts))
              (handler-case
                  (kube-merge-patch (missions-path mission "status")
                                    (obj "status" (obj "counts" patch "sessions" total
                                                       "phase" phase "reason" (or reason :null)
                                                       "observedGeneration" (or (jget object "metadata" "generation") 0))))
                (error (e) (log-warn "mission ~A status: ~A" mission e))))))))))

;;; A mission's state (docs/prd.md, Phase 12; multigr8-lck.1)

(defparameter +mission-done-states+ '("finished" "failed")
  "The session states in which a mission's session has nothing more to do.")

(defun mission-hold (object)
  "What OBJECT's spec.hold asks: :pause (start nothing new), :stop (stop its sessions
too), or NIL."
  (let ((hold (jget object "spec" "hold")))
    (cond ((equal hold "pause") :pause)
          ((equal hold "stop") :stop))))

(defun mission-held-p (mission)
  "True when MISSION (a name) is paused or stopped, so none of its sessions starts."
  (and mission (plusp (length mission))
       (mission-hold (with-state (gethash mission *missions*)))))

(defun mission-phase (object counts)
  "OBJECT's phase and why, from COUNTS, an alist of its sessions' states to how many:
(values phase reason-or-NIL)."
  (let* ((total (reduce #'+ counts :key #'cdr))
         (made (jlist object "status" "made"))
         (wanted (mapcar #'car (mission-sessions object)))
         (all-made (every (lambda (name) (member name made :test #'equal)) wanted)))
    (cond ((jget object "spec" "archived") (values "Archived" nil))
          ((eq (mission-hold object) :stop) (values "Paused" "stopped: its sessions are stopped, their workspaces kept"))
          ((eq (mission-hold object) :pause) (values "Paused" "paused: nothing new starts; running sessions go on"))
          ((jget object "status" "refused") (values "Blocked" (jget object "status" "refused")))
          ((and (zerop total) made all-made)
           (values "Blocked" "its sessions are gone"))
          ((and (equal "pipeline" (jget object "spec" "strategy")) (null (jget object "status" "plan")))
           (values "Planning" nil))
          ((and all-made (plusp total)
                (every (lambda (entry) (member (car entry) +mission-done-states+ :test #'equal)) counts))
           (values "Finished" nil))
          (t (values "Running" nil)))))

(defun mission-object-named (name)
  (or (with-state (gethash name *missions*)) (bad-request "no mission ~A" name)))

(defun hold-mission (name hold)
  "Pause (HOLD \"pause\"), stop (\"stop\") or continue (NIL) mission NAME. Stop stops
each session it has running or queued, recorded in status.stopped; Continue queues
them again, so they start as the caps allow. Returns the mission's name."
  (let* ((object (mission-object-named name))
         (stopped (jlist object "status" "stopped")))
    (kube-merge-patch (missions-path name) (obj "spec" (obj "hold" (or hold :null))))
    (cond ((equal hold "stop")
           (let ((now (loop for session in (mission-session-names name)
                            for claim = (get-claim session)
                            when (and claim (member (annotation claim (note "desired")) '("running" "queued")
                                                    :test #'equal))
                              do (stop-session session)
                              and collect session)))
             (kube-merge-patch (missions-path name "status")
                               (obj "status" (obj "stopped" (coerce (remove-duplicates (append stopped now) :test #'equal)
                                                                    'vector))))))
          ((null hold)
           (dolist (session stopped)
             (when (get-claim session) (set-desired session "queued")))
           (when stopped
             (kube-merge-patch (missions-path name "status") (obj "status" (obj "stopped" #()))))))
    (mark-mission-dirty name)
    name))

(defun report-missions-loop ()
  "Every second, the counts of missions whose sessions changed: within 2 s of a change."
  (loop while *running*
        do (handler-case (progn (report-dirty-missions) (start-due-runs))
             (error (e) (log-warn "missions: ~A" e)))
           (sleep 1)))

(defun reset-missions (items)
  "After a relist, forget Missions that are gone."
  (let ((names (mapcar #'object-name items)))
    (with-state
      (loop for name in (alexandria:hash-table-keys *missions*)
            unless (member name names :test #'equal)
              do (remhash name *missions*)))))

(defvar *missions-off* nil
  "Why Missions are off, the API's words, while the Mission resource isn't installed.")

(defparameter +missions-hint+
  "Missions need the Mission resource on the cluster: kubectl apply -f deploy/crd.yaml")

(defun watch-missions ()
  "Follow Missions while the resource is installed, and look for it again every
*RESOURCE-RECHECK-SECONDS* while it isn't (multigr8-4h5)."
  (loop while *running*
        do (handler-case
               (progn
                 (kube-request "GET" (missions-path) :query '(("limit" . "1")))
                 (when *missions-off*
                   (log-info "Missions on: the Mission resource is installed")
                   (setf *missions-off* nil))
                 (list-and-watch (missions-path) #'mission-event
                                 :running (lambda () *running*) :on-resync #'reset-missions))
             (kube-error (e)
               (if (member (kube-error-status e) '(403 404))
                   (progn (unless *missions-off*
                            (log-info "Missions off: ~A; looking again every ~D s"
                                      (kube-error-message e) *resource-recheck-seconds*))
                          (setf *missions-off* (kube-error-message e))
                          (sleep *resource-recheck-seconds*))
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
      (audit name "discard" (format nil "stopped it: ~A was kept instead" keep) :user "operator")
      (with-session-cluster (name)
        (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                          (obj "metadata" (obj "annotations" (obj (note "discarded") (iso-time)))))))
    (ignore-errors (kube-merge-patch (missions-path mission "status") (obj "status" (obj "kept" keep))))
    (obj "kept" keep "discarded" (coerce (remove keep names :test #'equal) 'vector))))

(defun delete-discarded-sessions ()
  "Delete sessions discarded more than *DISCARD-SECONDS* ago (from housekeeping)."
  (let ((now (get-universal-time)))
    (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
      (let ((claim (session-claim record)))
        (when (and claim (discard-due-p claim now))
          (log-info "session ~A: discarded a while ago; deleting it" (session-name record))
          (audit (session-name record) "delete" "deleted it, discarded more than the grace period ago")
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
    (let ((ceiling (jget spec "usageCeiling")))
      (unless (or (null ceiling) (and (integerp ceiling) (<= 1 ceiling 100)))
        (bad-request "the usage ceiling is a whole percent from 1 to 100")))
    (let ((schedule (jget spec "schedule")))
      (when (plusp (length (or schedule "")))
        (unless (parse-cron schedule)
          (bad-request "the schedule is cron, five fields in UTC, like 0 9 * * 1-5"))
        (unless (member strategy '("solo" "parallel" "bestOf") :test #'equal)
          (bad-request "only solo, parallel and best-of-N missions can be scheduled"))))
    (when (equal strategy "bestOf")
      (let ((n (jget spec "n")))
        (unless (and (integerp n) (<= 1 n 20)) (bad-request "best of n needs n from 1 to 20"))))
    (validate-spec (obj "agent" (jget spec "agent") "repo" (or (jget spec "repo") "") "image" (jget spec "image")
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
                   "usageCeiling" (or (jget spec "usageCeiling") :omit)
                   "schedule" (let ((s (jget spec "schedule"))) (if (plusp (length (or s ""))) s :omit))
                   "parallel" (if (equal (jget spec "strategy") "backlog") (or (jget spec "parallel") 2) :omit)
                   "agent" (jget spec "agent") "repo" (or (jget spec "repo") "") "base" (or (jget spec "base") "")
                   "image" (let ((image (jget spec "image"))) (if (plusp (length (or image ""))) image :omit))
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

;;; Archive and Delete (docs/prd.md, Phase 12; multigr8-lck.6)

(defun archive-mission (name archived)
  "Move mission NAME out of the sidebar (ARCHIVED true) or back. A mission still
working is stopped or paused first."
  (let ((object (mission-object-named name)))
    (when (and archived (member (jget object "status" "phase") '("Running" "Planning" "Waiting for approval")
                                :test #'equal))
      (bad-request "mission ~A is still working: pause or stop it first" name))
    (kube-merge-patch (missions-path name) (obj "spec" (obj "archived" (if archived t :null))))
    (mark-mission-dirty name)
    (obj "name" name "archived" (and archived t))))

(defun release-mission-session (name)
  "Make session NAME a plain session: no mission names it, and none owns its claim."
  (with-session-cluster (name)
    (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                      (obj "metadata" (obj "labels" (obj +label-mission+ :null)
                                           "annotations" (obj (note "mission") "")
                                           "ownerReferences" :null)))))

(defun mission-claims (mission)
  "The claims of MISSION's sessions, listed from the API: those made a moment ago,
or that this GUI hasn't seen, too."
  ;; On every cluster: a mission's sessions start on their projects' (multigr8-j31).
  (loop for cluster in (or *clusters* (list nil))
        append (with-cluster (cluster)
                 (jlist (kube-request "GET" (ns-path (sessions-namespace) "persistentvolumeclaims")
                                      :query `(("labelSelector" . ,(format nil "~A=~A" +label-mission+ mission))))
                        "items"))))

(defun delete-mission (name &key keep-sessions)
  "Delete mission NAME and, unless KEEP-SESSIONS, its sessions and their workspaces.
Kept, they stay as plain sessions: the mission first stops making sessions and says
they are to be kept, then lets go of each it has, and is deleted orphaning any it
still owns; one made in between is let go once it has gone (RECONCILE-MISSION).
Returns what went."
  (mission-object-named name)
  (let ((sessions (mission-session-names name)))
    (cond (keep-sessions
           (kube-merge-patch (missions-path name)
                             (obj "metadata" (obj "annotations" (obj +keep-sessions-annotation+ "true"))))
           (let ((claims (mission-claims name)))
             (dolist (claim claims) (release-mission-session (object-name claim)))
             (setf sessions (union sessions (mapcar #'object-name claims) :test #'equal)))
           (kube-request "DELETE" (missions-path name) :not-found nil
                                                       :query '(("propagationPolicy" . "Orphan"))))
          (t (kube-request "DELETE" (missions-path name) :not-found nil)))
    (obj "name" name
         (if keep-sessions "kept" "deleted") (coerce sessions 'vector))))
