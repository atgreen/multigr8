;;;; What the GUI knows about every session, kept current by watches, and handed
;;;; to browsers as server-sent events.

(in-package #:multigr8)

(defstruct session
  name claim pod
  ;; The name of the cluster it is on (multigr8-j31); NIL, the GUI's own.
  (cluster nil)
  (hook-state nil) (hook-detail nil) (hook-time nil)
  ;; Pending hosts: a list of (host . universal-time).
  (approvals '())
  ;; When tmux last saw output, for agents without hooks.
  (activity nil)
  ;; The state, and the agent's state, browsers were last told.
  (published nil) (agent-state-published nil)
  ;; What the agent is doing, from its last tool call, and when browsers were last
  ;; told of it (multigr8-3wz.1).
  (doing nil) (doing-published 0) (doing-time nil)
  ;; The screen its own process last pushed, when, and its last line: the live line
  ;; of an agent without tool hooks (multigr8-3wz.2).
  (screen nil) (screen-time nil) (last-line nil) (last-line-time nil)
  ;; What the screen says, less the agent's own furniture, and when that last changed:
  ;; the output that counts as work (multigr8-dmy.1).
  (content nil) (content-time nil)
  ;; Its recent screens, as (hash . time), newest first: a loop shows as the same few.
  (screen-history '())
  ;; What happened, as (time kind text), newest first (multigr8-3wz.3).
  (events '())
  ;; When its state last changed, as browsers saw it: the inbox's order.
  (since nil)
  ;; What it changed (SESSION-SUMMARY), and the state that was for.
  (summary-cache nil) (summary-key nil)
  ;; When the summary was read, and a lock so that cards asking at once share one
  ;; read (multigr8-oxs).
  (summary-time 0) (summary-lock (bt:make-lock "summary"))
  ;; Its own check's last result (RUN-CHECK).
  (check nil)
  ;; What its agent last reported it spent (RECORD-SPEND), and when that was last
  ;; written to its claim.
  (spend nil) (spend-saved 0)
  ;; Hosts whose refusal its terminal was told of, as (host . time).
  (explained '())
  ;; What its agent asked of the GUI through multigr8-mcp (multigr8-cub): the files
  ;; and images it offered, newest first; its open questions, oldest first; the
  ;; answers given, as (id . answer), until it takes them; and its own status line.
  (shared-items '()) (questions '()) (answers '()) (tool-status nil))

(defvar *sessions* (make-hash-table :test 'equal))
(defvar *state-lock* (bt:make-recursive-lock "multigr8 state"))
(defvar *running* nil)
(defvar *threads* '())

(defmacro with-state (&body body)
  `(bt:with-recursive-lock-held (*state-lock*) ,@body))

(defun session-record (name &key create)
  (with-state
    (or (gethash name *sessions*)
        (and create (setf (gethash name *sessions*) (make-session :name name))))))

;;; Derived state

(defparameter +hook-states+ '("working" "needs-input" "finished" "failed")
  "What a session reports: its agent's hooks the first three; multigr8-session
finished or failed when the agent exits, by its exit status.")
(defparameter +silence-seconds+ 90
  "How long an agent without hooks may be quiet before it is taken to be waiting.")
(defparameter +approval-seconds+ 600
  "How long an unanswered approval stays on screen; the node gave up after 60 s,
but allowing it still lets the agent's next try through.")

(defparameter *stuck-seconds* 600
  "How long a working session may go without its screen changing or a tool call before
it is stuck (MULTIGR8_STUCK_MINUTES).")

(defparameter +loop-window+ 300 "How far back a loop is looked for, in seconds.")

(defun session-looping-p (record)
  "True when RECORD's screen keeps coming back to the same one or two: six or more
changes in the last +LOOP-WINDOW+ seconds among at most two screens."
  (let* ((since (- (get-universal-time) +loop-window+))
         (recent (remove-if (lambda (entry) (< (cdr entry) since)) (session-screen-history record))))
    (and (>= (length recent) 6)
         (<= (length (remove-duplicates (mapcar #'car recent))) 2))))

(defun session-stuck-p (record)
  "True when working RECORD hasn't moved for *STUCK-SECONDS*: no screen change, tool
call or state report. A session nothing was heard from isn't judged."
  (let ((last (reduce #'max (remove nil (list (session-screen-time record) (session-doing-time record)
                                               (session-hook-time record) (session-activity record)))
                      :initial-value 0)))
    (and (plusp last) (> (- (get-universal-time) last) *stuck-seconds*))))

(defun agent-has-hooks-p (agent) (member agent '("claude" "codex") :test #'equal))

(defun pod-waiting-reason (pod)
  "Why POD has not started, in a few words, or NIL."
  (loop for status in (append (jlist pod "status" "initContainerStatuses")
                              (jlist pod "status" "containerStatuses"))
        for waiting = (jget status "state" "waiting")
        when (and waiting (not (member (jget waiting "reason") '("PodInitializing" "ContainerCreating")
                                       :test #'equal)))
          return (format nil "~A~@[: ~A~]" (jget waiting "reason")
                         (and (jget waiting "message") (truncate-string (jget waiting "message") 200)))
        finally (return (loop for condition in (jlist pod "status" "conditions")
                              when (and (equal (jget condition "status") "False")
                                        (jget condition "message"))
                                return (truncate-string (jget condition "message") 200)))))

;;; The boot log: a starting session's steps, from its Pod, for the pane to show as
;;; they happen rather than Kubernetes' one line about incomplete containers.

(defun image-short-name (image)
  "IMAGE without its registry and path: multigr8-agent:a6a84da."
  (let ((slash (position #\/ image :from-end t)))
    (if slash (subseq image (1+ slash)) image)))

(defun container-status (pod name)
  (find name (append (jlist pod "status" "initContainerStatuses") (jlist pod "status" "containerStatuses"))
        :key (lambda (status) (jget status "name")) :test #'equal))

(defun pod-condition (pod type)
  (find type (jlist pod "status" "conditions") :key (lambda (c) (jget c "type")) :test #'equal))

(defun boot-step (label done &key since until failed note)
  "One step of the boot log: DONE, or FAILED (with NOTE), else still to come."
  (obj "label" label "state" (cond (failed "failed") (done "done") (t "todo"))
       "since" (or since :null) "until" (or until :null) "note" (or note :null)))

(defun container-step (pod name label &key since)
  "The step of POD's container NAME: done once it has run to success (or runs, for
the last), failed when it can't start or exits badly."
  (let* ((status (container-status pod name))
         (state (and status (jget status "state")))
         (waiting (and state (jget state "waiting")))
         (terminated (and state (jget state "terminated")))
         (running (and state (jget state "running"))))
    (cond (terminated
           (let ((ok (eql 0 (jget terminated "exitCode"))))
             (boot-step label ok :since (jget terminated "startedAt") :until (jget terminated "finishedAt")
                                 :failed (not ok)
                                 :note (and (not ok) (format nil "exited ~A" (jget terminated "exitCode"))))))
          (running (boot-step label (equal name "agent") :since (jget running "startedAt")
                                                         :until (and (equal name "agent") (jget running "startedAt"))))
          ((and waiting (not (member (jget waiting "reason") '("PodInitializing" "ContainerCreating") :test #'equal)))
           (boot-step label nil :since since :failed t
                                :note (format nil "~A~@[: ~A~]" (jget waiting "reason")
                                              (and (jget waiting "message") (truncate-string (jget waiting "message") 160)))))
          (t (boot-step label nil :since since)))))

(defun boot-steps (claim pod)
  "A starting session's steps, in order, from its CLAIM and POD."
  (let* ((created (and pod (jget pod "metadata" "creationTimestamp")))
         (scheduled (and pod (pod-condition pod "PodScheduled")))
         (scheduled-at (and scheduled (equal (jget scheduled "status") "True") (jget scheduled "lastTransitionTime")))
         (node (and pod (jget pod "spec" "nodeName")))
         (inits (and pod (mapcar (lambda (c) (jget c "name")) (jlist pod "spec" "initContainers"))))
         (first-container (or (first inits) "agent"))
         (first-status (and pod (container-status pod first-container)))
         (first-started (and first-status
                             (or (jget first-status "state" "running" "startedAt")
                                 (jget first-status "state" "terminated" "startedAt"))))
         (image (and pod (jget (first (append (jlist pod "spec" "initContainers") (jlist pod "spec" "containers"))) "image")))
         (repo (and claim (annotation claim (note "repo"))))
         (agent (or (and claim (annotation claim (note "agent"))) "the agent"))
         (fenced (and pod (find "gr8s.io/NetworkReady" (jlist pod "spec" "readinessGates")
                                :key (lambda (g) (jget g "conditionType")) :test #'equal)))
         (fence (and fenced (pod-condition pod "gr8s.io/NetworkReady"))))
    (if (null pod)
        (list (boot-step "making the Pod" nil))
        (remove nil
                (list (boot-step (if node (format nil "scheduled on ~A" node) "finding a node") scheduled-at
                                 :since created :until scheduled-at
                                 :note (and scheduled (not scheduled-at) (jget scheduled "message")))
                      (and fenced
                           (boot-step "fencing the network (gr8s)" (equal (and fence (jget fence "status")) "True")
                                      :since created :until (and fence (jget fence "lastTransitionTime"))))
                      ;; The first container starts once the image is on the node.
                      (let ((step (container-step pod first-container "") ))
                        (if (equal (jget step "state") "failed")
                            (boot-step (format nil "pulling ~A" (image-short-name image)) nil
                                       :since scheduled-at :failed t :note (jget step "note"))
                            (boot-step (format nil "pulling ~A" (image-short-name image)) first-started
                                       :since scheduled-at :until first-started)))
                      ;; The first container waiting on its image is the pull's failure, said once.
                      (and (member "clone" inits :test #'equal)
                           (let ((label (if (plusp (length (or repo "")))
                                            (format nil "cloning ~A" (or (repo-project repo) repo))
                                            "preparing the workspace")))
                             (if (and (equal first-container "clone") (null first-started))
                                 (boot-step label nil)
                                 (container-step pod "clone" label))))
                      (and (member "gr8" inits :test #'equal)
                           (container-step pod "gr8" "copying gr8 in"))
                      (container-step pod "agent" (format nil "starting ~A" agent)))))))

(defun session-state (record)
  "One of queued, starting, working, idle, needs-you, stuck, finished, stopped, failed."
  (let* ((claim (session-claim record))
         (pod (session-pod record))
         (phase (and pod (jget pod "status" "phase")))
         (agent (and claim (annotation claim (note "agent")))))
    (cond ((null pod)
           (let ((desired (and claim (annotation claim (note "desired")))))
             (cond ((equal desired "running") "starting")
                   ((equal desired "queued") "queued")
                   (t "stopped"))))
          ((jget pod "metadata" "deletionTimestamp") "stopped")
          ((equal phase "Failed") "failed")
          ((equal phase "Succeeded") "stopped")
          ((not (equal phase "Running")) "starting")
          ((session-approvals record) "needs-you")
          ((session-questions record) "needs-you")
          ;; Reported by any agent's session when the agent exits; for an agent
          ;; without hooks, finished means only that.
          ((equal (session-hook-state record) "failed") "failed")
          ((and (not (agent-has-hooks-p agent)) (equal (session-hook-state record) "finished"))
           "finished")
          ((not (agent-has-hooks-p agent))
           (let ((activity (session-activity record)))
             (cond ((session-looping-p record) "stuck")
                   ;; A quiet shell may be at its prompt or running something
                   ;; silent; nothing waits on a decision (multigr8-6h3).
                   ((and activity (> (- (get-universal-time) activity) +silence-seconds+))
                    (if (equal agent "bash") "idle" "needs-you"))
                   (t "working"))))
          ;; What the agent reported outlasts a screen that alternates, a cursor
          ;; or a clock (multigr8-5p7).
          ((equal (session-hook-state record) "needs-input") "needs-you")
          ((equal (session-hook-state record) "finished") "finished")
          ((session-looping-p record) "stuck")
          ((session-stuck-p record) "stuck")
          (t "working"))))

(defparameter +recent-output-seconds+ 20
  "How recently a terminal must have had output for its agent to be taken as working
when the agent has reported nothing itself.")

(defun workspace-state (record)
  "Where session RECORD's workspace is: queued, starting, online, stopping, stopped,
failed, or unknown while its cluster can't be reached (docs/prd.md; multigr8-dmy.1). The agent's own state is AGENT-STATE."
  (let* ((claim (session-claim record))
         (pod (session-pod record))
         (phase (and pod (jget pod "status" "phase"))))
    (cond ((record-cluster-failure record) "unknown") ; its cluster can't be reached (multigr8-j31)
          ((null pod)
           (let ((desired (and claim (annotation claim (note "desired")))))
             (cond ((equal desired "running") "starting")
                   ((equal desired "queued") "queued")
                   (t "stopped"))))
          ((jget pod "metadata" "deletionTimestamp") "stopping")
          ((equal phase "Failed") "failed")
          ((equal phase "Succeeded") "stopped")
          ((not (equal phase "Running")) "starting")
          (t "online"))))

(defun agent-state (record &key (now (get-universal-time)))
  "What session RECORD's agent is doing, while its workspace is online: working, idle,
awaiting (you: an approval or a question), blocked (no progress), exited, or unknown
when nothing says; NIL while the workspace isn't online. Only what the agent reported,
gr8s's approvals and the terminal's own output count: nothing is guessed
(multigr8-dmy.1)."
  (when (equal (workspace-state record) "online")
    (let* ((agent (let ((claim (session-claim record))) (and claim (annotation claim (note "agent")))))
           (hook (session-hook-state record))
           ;; Output: what its screen says changing, not its interface redrawing; and,
           ;; for an agent without hooks, tmux's word that the window had output.
           (activity (let ((times (remove nil (list (and (not (agent-has-hooks-p agent)) (session-activity record))
                                                    (session-content-time record)))))
                       (and times (reduce #'max times))))
           (recent (and activity (<= (- now activity) +recent-output-seconds+))))
      (cond ((session-approvals record) "awaiting")
            ((equal hook "failed") "exited")
            ((and hook (not (agent-has-hooks-p agent)))
             ;; Without hooks, a report means only that the agent exited.
             (if (equal hook "finished") "exited" "unknown"))
            ((equal hook "needs-input") "awaiting")
            ((equal hook "finished") "idle")
            ((or (session-looping-p record) (session-stuck-p record)) "blocked")
            ((equal hook "working") "working")
            (recent "working")
            ;; A quiet shell is at its prompt or running something silent.
            ((and (equal agent "bash") activity) "idle")
            (t "unknown")))))

(defun running-count (&optional mission)
  "How many sessions run or are starting, queued ones not counted; only MISSION's
when given."
  (with-state
    (loop for record being the hash-values of *sessions*
          for claim = (session-claim record)
          ;; A Pod still up holds its slot, whatever its agent did.
          count (and (or (null mission) (and claim (equal mission (annotation claim (note "mission")))))
                     (or (member (session-state record) '("starting" "working" "idle" "needs-you" "finished")
                            :test #'equal)
                         (equal "Running" (jget (session-pod record) "status" "phase")))))))

(defun note-started (name)
  (with-state
    (let ((record (session-record name)))
      (when (and record (session-claim record))
        ;; Seen as starting until the claim and Pod watches catch up.
        (setf (gethash (note "desired") (object-annotations (session-claim record))) "running")))))

(defun queue-detail (claim)
  (let* ((at (annotation claim (note "start-at")))
         (ceiling (mission-ceiling (annotation claim (note "mission"))))
         (hold (usage-hold ceiling)))
    (cond ((and at (plusp (length at)) (not (start-due-p (claim-spec claim))))
           (format nil "starts at ~A" at))
          (hold (hold-words hold ceiling))
          (t "waiting for a free slot"))))

(defun prompt-brief (prompt &optional (limit 80))
  "PROMPT's first non-blank line, cut at LIMIT characters with an ellipsis, or NIL."
  (let ((line (find-if (lambda (l) (plusp (length (string-trim '(#\Space #\Tab #\Return) l))))
                       (split-sequence:split-sequence #\Newline (or prompt "")))))
    (when line
      (let ((line (string-trim '(#\Space #\Tab #\Return) line)))
        (if (> (length line) limit)
            (concatenate 'string (string-right-trim " " (subseq line 0 (1- limit))) "…")
            line)))))

(defun session-json (record)
  (let* ((claim (session-claim record))
         (pod (session-pod record))
         (spec (if claim (claim-spec claim) (obj))))
    (obj "name" (session-name record)
         "cluster" (or (session-cluster record) (current-cluster-name) :null)
         "clusterFailure" (or (record-cluster-failure record) :null)
         "title" (jget spec "title") "repo" (jget spec "repo") "branch" (jget spec "branch")
         ;; The prompt's first line, for a title when it has none (multigr8-a6s).
         "brief" (or (prompt-brief (and claim (annotation claim (note "prompt")))) :null)
         "agent" (jget spec "agent") "created" (jget spec "created")
         "size" (jget spec "size") "startAt" (jget spec "startAt")
         "agentSession" (jget spec "agentSession")
         ;; Its workspace and its agent, told apart (multigr8-dmy.1).
         "workspaceState" (workspace-state record)
         "agentState" (or (agent-state record) :null)
         "mission" (let ((mission (jget spec "mission"))) (if (plusp (length mission)) mission :null))
         ;; What it starts from, and what it ran by digest (multigr8-kdw.4).
         "image" (session-image spec)
         "imageDigest" (or (and claim (annotation claim (note "image-digest"))) :null)
         ;; The agent it logs in once for everyone (multigr8-dfw).
         "login" (let ((login (jget spec "login"))) (if (plusp (length (or login ""))) login :null))
         "project" (or (repo-project (jget spec "repo")) :null)
         ;; The Project it is in (multigr8-kdw.1): the one it was made in, else its repository's.
         "projectName" (or (and claim (session-project-name claim)) :null)
         "tags" (or (jget spec "tags") #())
         "doing" (or (session-doing record) :null)
         "lastLine" (or (session-last-line record) :null)
         "lastLineAt" (let ((time (session-last-line-time record))) (if time (iso-time time) :null))
         "since" (if (session-since record) (iso-time (session-since record)) :null)
         "spend" (or (session-spend-of record) :null)
         "discarded" (or (and claim (let ((at (annotation claim (note "discarded")))) (and at (plusp (length at)) at))) :null)
         "pr" (or (and claim (let ((pr (annotation claim (note "pr")))) (and pr (plusp (length pr)) pr))) :null)
         "hosts" (or (jget spec "hosts") #())
         "approved" (coerce (approved-hosts claim) 'vector)
         "state" (session-state record)
         "detail" (or (and (null pod) claim (equal (annotation claim (note "desired")) "queued")
                           (queue-detail claim))
                      (and pod (not (equal (jget pod "status" "phase") "Running")) (pod-waiting-reason pod))
                      (session-hook-detail record) :null)
         "phase" (or (and pod (jget pod "status" "phase")) :null)
         "node" (or (and pod (jget pod "spec" "nodeName")) :null)
         "approvals" (coerce (loop for (host . time) in (session-approvals record)
                                   collect (obj "host" host "time" (iso-time time)))
                             'vector)
         ;; What its agent asked through multigr8-mcp (multigr8-cub).
         "questions" (coerce (mapcar #'question-json (session-questions record)) 'vector)
         "toolStatus" (session-status-json record)
         "shared" (length (session-shared-items record))
         "sharedLatest" (or (getf (first (session-shared-items record)) :id) :null)
         "tmux" (coerce (session-tmux) 'vector)
         "boot" (if (equal (session-state record) "starting") (coerce (boot-steps claim pod) 'vector) :null))))

(defun sessions-json ()
  (with-state
    (let ((records (sort (loop for r being the hash-values of *sessions* when (session-claim r) collect r)
                         #'string> :key (lambda (r) (or (annotation (session-claim r) (note "created")) "")))))
      (coerce (mapcar #'session-json records) 'vector))))

;;; Subscribers (server-sent events)

(defstruct subscriber
  (queue '()) (lock (bt:make-lock "subscriber")) (ready (bt:make-condition-variable)) (closed nil))

(defvar *subscribers* '())
(defvar *subscribers-lock* (bt:make-lock "subscribers"))

(defun subscribe ()
  (let ((s (make-subscriber)))
    (bt:with-lock-held (*subscribers-lock*) (push s *subscribers*))
    s))

(defun unsubscribe (s)
  (setf (subscriber-closed s) t)
  (bt:with-lock-held (*subscribers-lock*) (setf *subscribers* (remove s *subscribers*))))

(defun publish (event data)
  "Send EVENT with DATA (JSON) to every browser."
  (let ((message (format nil "event: ~A~%data: ~A~%~%" event (to-json data))))
    (dolist (s (bt:with-lock-held (*subscribers-lock*) (copy-list *subscribers*)))
      (bt:with-lock-held ((subscriber-lock s))
        (when (< (length (subscriber-queue s)) 1000)
          (setf (subscriber-queue s) (append (subscriber-queue s) (list message))))
        (bt:condition-notify (subscriber-ready s))))))

(defun next-message (s timeout)
  "The subscriber's next message, or NIL after TIMEOUT seconds."
  (bt:with-lock-held ((subscriber-lock s))
    (unless (subscriber-queue s)
      (bt:condition-wait (subscriber-ready s) (subscriber-lock s) :timeout timeout))
    (pop (subscriber-queue s))))

(defparameter +timeline-limit+ 200 "How many events a session's timeline keeps.")

(defun timeline-add (record kind text &optional ref)
  "Note on RECORD's timeline that KIND happened, described by TEXT; REF, what it
refers to, such as an offered file's id."
  (with-state
    (let ((events (cons (list (get-universal-time) kind text ref) (session-events record))))
      (setf (session-events record) (subseq events 0 (min (length events) +timeline-limit+))))))

(defun session-timeline (name)
  "Session NAME's timeline, oldest first: its own events, and its network flows from
the history store, each as {time, kind, text}."
  (let* ((record (session-record name))
         (own (and record (mapcar (lambda (event)
                                    (destructuring-bind (time kind text &optional ref) event
                                      (let ((json (obj "time" (iso-time time) "kind" kind "text" text)))
                                        (when ref (setf (gethash "ref" json) ref))
                                        json)))
                                  (reverse (with-state (session-events record))))))
         (flows (map 'list (lambda (flow)
                             (obj "time" (or (jget flow "time") "") "kind" "network"
                                  "text" (format nil "~@[~A ~]~A" (jget flow "verdict")
                                                 (or (jget flow "host") (jget flow "address") ""))
                                  ;; Traffic that went through is shown on request; a
                                  ;; held or refused connection always (multigr8-ab7).
                                  "routine" (not (member (jget flow "verdict") '("PENDING" "DROPPED" "DENIED" "REFUSED")
                                                         :test #'equal))
                                  ;; The flow itself, so the decision and the outcome can be
                                  ;; told apart and repeats grouped (multigr8-dmy.7).
                                  "flow" flow))
                     (session-history name))))
    (coerce (stable-sort (append own (reverse flows)) #'string< :key (lambda (e) (jget e "time"))) 'vector)))

(defvar *dirty-missions* '())
(defvar *dirty-missions-lock* (bt:make-lock "dirty missions"))

(defun mark-mission-dirty (mission)
  "MISSION's counts are to be written again (REPORT-DIRTY-MISSIONS)."
  (when (and mission (plusp (length mission)))
    (bt:with-lock-held (*dirty-missions-lock*) (pushnew mission *dirty-missions* :test #'equal))))

(defun take-dirty-missions ()
  (bt:with-lock-held (*dirty-missions-lock*) (shiftf *dirty-missions* '())))

(defun changed (record &optional previous-state)
  "Tell browsers about RECORD, and notify when it newly needs you or finished."
  (let ((json (session-json record)))
    (let ((was (session-published record))
          (now (jget json "state")))
      (when (and was (not (equal was now)))
        (timeline-add record "state" (format nil "~A → ~A" was now))
        (when (member now '("stopped" "failed") :test #'equal)
          (setf *queue-due* t))
        ;; A finished turn is a point to rewind to (multigr8-uuz.6).
        (when (and (equal now "finished") (equal "Running" (jget (session-pod record) "status" "phase")))
          (let ((name (session-name record)))
            (spawn "snapshot" (lambda () (ignore-errors (take-snapshot name)))))))
      (when (or (null (session-since record)) (not (equal was now)))
        (setf (session-since record) (get-universal-time))
        (setf (gethash "since" json) (iso-time (session-since record)))))
    (publish "session" json)
    (mark-mission-dirty (jget json "mission"))
    (setf (session-agent-state-published record) (jget json "agentState"))
    (let ((state (jget json "state")))
      (setf (session-published record) state)
      (when (and previous-state (not (equal state previous-state))
                 (member state '("needs-you" "idle" "finished" "failed") :test #'equal))
        (notify-session json)))))

(defmacro updating ((record name &key create) &body body)
  "Run BODY with RECORD bound to session NAME's record, then publish what changed."
  (let ((before (gensym)))
    `(let ((,record (session-record ,name :create ,create)))
       (when ,record
         (let ((,before (with-state (session-state ,record))))
           (with-state ,@body)
           (changed ,record ,before))))))

;;; Watch handlers

(defun claim-event (type claim)
  (let ((name (object-name claim)))
    (cond ((not (claim-for-cluster-p name))
           ;; A session of that name is on another cluster: this one can't take it over.
           (log-warn "cluster ~A: ignoring claim ~A, a session on another cluster" (current-cluster-name) name))
          ((string= type "DELETED")
           (with-state (remhash name *sessions*))
           (mark-mission-dirty (annotation claim (note "mission")))
           (publish "removed" (obj "name" name)))
          (t
           (updating (record name :create t)
             (setf (session-claim record) claim
                   (session-cluster record) (current-cluster-name)))))))

(defun pod-event (type pod)
  (let ((name (label pod +label-session+)))
    (when (label pod +label-build-of+) (build-event type pod))
    (when (and name (not (claim-for-cluster-p name)))
      (setf name nil))
    (when name
      (updating (record name :create t)
        (if (string= type "DELETED")
            (setf *queue-due* t         ; its slot is free only now
                  (session-pod record) nil
                  (session-hook-state record) nil
                  (session-hook-detail record) nil
                  (session-approvals record) '())
            (progn
              (setf (session-pod record) pod)
              ;; Hook state is written back to the Pod, so a restarted GUI knows it.
              (when-let (state (annotation pod (note "state")))
                (unless (session-hook-state record)
                  (setf (session-hook-state record) state
                        (session-hook-detail record) (annotation pod (note "state-detail"))))))))
        (unless (string= type "DELETED") (note-image-digest name pod)))))

(defun note-image-digest (name pod)
  "Keep on session NAME's claim the image, by digest, its Pod runs (multigr8-kdw.4), when
it is new: what the session ran, whatever the tag later points at."
  (let ((digest (pod-image-digest pod))
        (claim (with-state (let ((record (session-record name))) (and record (session-claim record))))))
    (when (and digest claim (not (equal digest (annotation claim (note "image-digest")))))
      ;; Seen at once, so the next event doesn't write it again.
      (with-state (setf (gethash (note "image-digest") (object-annotations claim)) digest))
      (ignore-errors
       (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                         (obj "metadata" (obj "annotations" (obj (note "image-digest") digest))))))))

(defun reset-kind (kind items)
  "After a relist, forget objects of KIND (:claim or :pod) of the cluster bound now
that are gone."
  (let ((names (mapcar (lambda (o) (if (eq kind :claim) (object-name o) (label o +label-session+))) items)))
    (with-state
      (loop for record in (alexandria:hash-table-values *sessions*)
            unless (or (member (session-name record) names :test #'equal)
                       (not (session-here-p record)))
              do (if (eq kind :claim)
                     (remhash (session-name record) *sessions*)
                     (setf (session-pod record) nil))))))

;;; Hooks

(defun record-hook (name state detail)
  "Session NAME's agent reports STATE."
  (with-session-cluster (name)
    (unless (member state +hook-states+ :test #'equal)
      (bad-request "unknown state ~S" state))
    (let ((record (session-record name)))
      (when record (timeline-add record "hook" (format nil "~A~@[: ~A~]" state detail))))
    (updating (record name)
      (setf (session-hook-state record) state
            (session-hook-detail record) detail
            (session-hook-time record) (get-universal-time)))
    (ignore-errors
     (kube-merge-patch (ns-path (sessions-namespace) "pods" name)
                       (obj "metadata" (obj "annotations" (obj (note "state") state
                                                               (note "state-detail") (or detail :null)
                                                               (note "state-time") (iso-time))))))
    state))

(defun record-activity (name)
  "Session NAME's terminal had output: what its own process reports for an agent
without hooks, at most every 30 s, so the silence fallback needs no polling. The
time is when the GUI heard it, not the Pod's clock, and nothing is written back."
  (updating (record name)
    (setf (session-activity record) (get-universal-time))))

(defun doing-line (event)
  "One line, at most 80 long, saying what Claude Code's PreToolUse EVENT does, or NIL."
  (let* ((tool (jget event "tool_name"))
         (input (or (jget event "tool_input") (obj)))
         (path (let ((file (jget input "file_path")))
                 (and file (let ((work (concatenate 'string +home+ "/work/")))
                             (if (alexandria:starts-with-subseq work file) (subseq file (length work)) file)))))
         (line (cond ((null tool) nil)
                     ((equal tool "Bash")
                      (let ((command (or (jget input "command") "")))
                        (format nil "$ ~A" (subseq command 0 (or (position #\Newline command) (length command))))))
                     ((and path (member tool '("Edit" "MultiEdit" "NotebookEdit") :test #'equal))
                      (format nil "editing ~A" path))
                     ((and path (equal tool "Write")) (format nil "writing ~A" path))
                     ((and path (equal tool "Read")) (format nil "reading ~A" path))
                     ((and (equal tool "WebFetch") (jget input "url"))
                      (format nil "fetching ~A" (or (nth-value 1 (ignore-errors (parse-url (jget input "url")))) (jget input "url"))))
                     ((and (equal tool "WebSearch") (jget input "query")) (format nil "searching for ~A" (jget input "query")))
                     ((and (member tool '("Grep" "Glob") :test #'equal) (jget input "pattern"))
                      (format nil "~(~A~) ~A" tool (jget input "pattern")))
                     ((and (member tool '("Task" "Agent") :test #'equal) (jget input "description"))
                      (format nil "agent: ~A" (jget input "description")))
                     (t tool))))
    (and line (truncate-string line 80))))

(defvar *pending-live-lines* '()
  "Sessions whose live line changed within a second of the last time browsers were told.")

(defun publish-soon (record)
  "Tell browsers of RECORD's live line now, or with the next FLUSH-LIVE-LINES when they
heard of it less than a second ago."
  (let ((now (get-universal-time)))
    (if (>= (- now (session-doing-published record)) 1)
        (progn (setf (session-doing-published record) now)
               (changed record))
        (with-state (pushnew (session-name record) *pending-live-lines* :test #'equal)))))

(defun record-doing (name body)
  "Session NAME's agent is about to run a tool, its PreToolUse event BODY: keep the
line saying so, and tell browsers, at most once a second per session. Nothing is
written to the cluster."
  (let ((line (doing-line (ignore-errors (parse-json body))))
        (record (session-record name)))
    (when (and line record)
      (with-state (setf (session-doing record) line
                        (session-doing-time record) (get-universal-time)))
      (timeline-add record "tool" line)
      (publish-soon record))))

(defparameter +screen-lines+ 60 "How many of a screen's last lines the GUI keeps.")
(defparameter +screen-columns+ 240 "How much of each line it keeps.")

(defun split-lines (text) (split-sequence:split-sequence #\Newline text))

(defun cap-screen (text)
  "TEXT's last +SCREEN-LINES+ lines, each cut to +SCREEN-COLUMNS+, trailing blanks gone."
  (let* ((lines (split-lines (string-right-trim '(#\Newline #\Space #\Return) text)))
         (lines (last lines +screen-lines+)))
    (format nil "~{~A~^~%~}"
            (mapcar (lambda (line) (let ((line (string-right-trim '(#\Space #\Return) line)))
                                     (subseq line 0 (min (length line) +screen-columns+))))
                    lines))))

(defun screen-chrome-p (line)
  "True when LINE (trimmed) is an agent screen's own furniture, not what the agent is
doing: Claude Code's mode line and hints, a prompt or the box round it, tmux's status
line, a turn's spinner or tally (multigr8-dmy.2)."
  (let ((lower (string-downcase line)))
    (flet ((all-of (chars) (every (lambda (c) (find c chars)) line))
           (starts (prefix) (alexandria:starts-with-subseq prefix lower)))
      (or (some (lambda (hint) (search hint lower))
                '("shift+tab to cycle" "? for shortcuts" "esc to interrupt"))
          (and (search "ctrl+" lower) (search " to " lower))
          (let ((words (string-left-trim "⏵▶►»>· " lower)))
            (some (lambda (mode) (alexandria:starts-with-subseq mode words))
                  '("auto mode" "plan mode" "accept edits" "bypass permissions" "manual mode")))
          (all-of " >❯›│")
          (starts "❯ ") (starts "› ")
          (all-of " ─━│┃╭╮╰╯┌┐└┘├┤═║╔╗╚╝")
          ;; tmux: [session] 0:window*
          (let ((close (and (starts "[") (search "] " lower))))
            (and close (< (+ close 2) (length lower)) (digit-char-p (char lower (+ close 2)))))
          (and (> (length line) 1) (find (char line 0) "✻✶✳✢✽·") (char= (char line 1) #\Space))))))

(defun screen-content (screen)
  "SCREEN's lines that say something, as one string: not blank, not SCREEN-CHROME-P."
  (format nil "~{~A~^~%~}"
          (loop for line in (split-lines screen)
                for trimmed = (string-trim '(#\Space #\Tab) (substitute #\Space (code-char 160) line))
                when (and (plusp (length trimmed)) (not (screen-chrome-p trimmed)))
                  collect trimmed)))

(defun meaningful-screen-line (screen)
  "The last line of SCREEN that says something: not empty and not SCREEN-CHROME-P. A
no-break space, as Claude Code puts after its prompt, counts as a space."
  (find-if (lambda (line)
             (let ((trimmed (string-trim '(#\Space #\Tab) (substitute #\Space (code-char 160) line))))
               (and (plusp (length trimmed)) (not (screen-chrome-p trimmed)))))
           (reverse (split-lines screen))))

(defun record-screen (name text)
  "Session NAME's own process pushed its screen, TEXT: keep it, capped, and its last
non-empty line, telling browsers when that line changed, at most once a second."
  (let ((record (session-record name)))
    (when record
      (let* ((screen (cap-screen (or text "")))
             (line (let ((found (meaningful-screen-line screen)))
                     (and found (truncate-string (string-trim " " found) 80))))
             (content (screen-content screen)))
        (let ((changed-line (with-state
                              ;; Only a change is progress, and goes in the history.
                              (unless (equal screen (session-screen record))
                                (let ((now (get-universal-time)))
                                  (setf (session-screen record) screen
                                        (session-screen-time record) now
                                        (session-screen-history record)
                                        (subseq (cons (cons (sxhash screen) now) (session-screen-history record))
                                                0 (min 8 (1+ (length (session-screen-history record))))))))
                              ;; An agent's interface redraws its hints and prompt box
                              ;; when idle: only a change in what it says is work.
                              (unless (equal content (session-content record))
                                ;; The first screen seen, as after a restart, is no news.
                                (when (session-content record)
                                  (setf (session-content-time record) (get-universal-time)))
                                (setf (session-content record) content))
                              ;; Compared as kept, so an unchanged line isn't news.
                              (unless (equal line (session-last-line record))
                                (setf (session-last-line record) line
                                      (session-last-line-time record) (get-universal-time))
                                t))))
          (when changed-line (publish-soon record)))))))

(defun flush-live-lines ()
  "Tell browsers the live lines held back since the last second."
  (dolist (name (with-state (shiftf *pending-live-lines* '())))
    (let ((record (session-record name)))
      (when record
        (setf (session-doing-published record) (get-universal-time))
        (changed record)))))

(defun exit-detail (status oom)
  "What an agent's exit with STATUS says; OOM only when the container's cgroup
counted an out-of-memory kill while it ran, since 137 alone is any SIGKILL
(multigr8-jlb)."
  (format nil "Agent exited · ~D~:[~; · out of memory: the kernel killed it at the container's limit~]"
          status oom))

(defun hook-detail (state body)
  "A line for the notification, from an agent hook's event JSON."
  (let ((event (ignore-errors (parse-json body))))
    (or (and (hash-table-p event) (integerp (jget event "exit"))
             (exit-detail (jget event "exit") (eq (jget event "oomKill") t)))
        (and (hash-table-p event)
             (or (jget event "message")
                 (jget event "last-assistant-message")
                 (jget event "last_assistant_message")))
        (cond ((equal state "finished") "finished its turn")
              ((equal state "needs-input") "is waiting for you")))))

;;; Flows: approvals and history

;;; A refused host, explained in the session's terminal (multigr8-1uy.11): on a
;;; laptop gr8 says why a connection failed; in a Pod the GUI, which sees the flows,
;;; says it on tmux's status line, where it doesn't mix with the agent's output.

(defparameter +explain-again-seconds+ 600
  "A host's refusal is explained again in a session only after this long.")

(defun refusal-message (host verdict &optional reason)
  "The terminal's explanation of a connection to HOST with VERDICT; NIL unless it
was held or refused. REASON is gr8s's, for a request it stopped."
  (cond (reason (format nil "multigr8: gr8s stopped a request to ~A: ~A" host reason))
        ((equal verdict "PENDING")
         (format nil "multigr8: ~A is not on this session's allowed hosts; the connection waits until you approve it in multigr8." host))
        ((member verdict '("DROPPED" "DENIED" "REFUSED") :test #'equal)
         (format nil "multigr8: ~A was refused: it is not allowed for this session. Allow it in multigr8 to reach it." host))))

(defun explain-due-p (explained host now)
  "True unless HOST was explained in EXPLAINED ((host . time)...) lately."
  (let ((last (cdr (assoc host explained :test #'string=))))
    (or (null last) (>= (- now last) +explain-again-seconds+))))

(defparameter +explain-script+
  "for c in $(\"$1\" -S \"$2\" list-clients -F '#{client_name}'); do
  \"$1\" -S \"$2\" display-message -c \"$c\" -d 15000 \"$3\"
done"
  "Show $3 on the status line of every terminal attached to the session's tmux ($1,
socket $2). From outside tmux, display-message reaches a client only when named;
with none attached the inbox's approval card says the same.")

(defun refused-request-reason (flow)
  "Why gr8s stopped FLOW, a request, itself -- a stand-in credential bound elsewhere,
say -- or NIL. A request it relayed is DROPPED also when the server answered with an
error: the server's answer, which the agent sees, not a refusal to explain."
  (and (equal (jget flow "l7" "type") "http") (equal (jget flow "verdict") "DROPPED")
       (jget flow "l7" "audit")))

(defun explained-flow-p (flow)
  "True when FLOW may need explaining: a connection gr8s may have held or refused, or
a request it stopped."
  (and (flow-host flow)
       (or (not (equal (jget flow "l7" "type") "http")) (refused-request-reason flow))))

(defun explain-refusal (name host verdict &optional reason)
  "Tell session NAME's terminal why HOST was held or refused, once a while."
  (with-session-cluster (name)
    (let ((message (refusal-message host verdict reason))
          (now (get-universal-time)))
      (when (and message
                 (with-state
                   (let ((record (session-record name)))
                     (when (and record (explain-due-p (session-explained record) host now))
                       (setf (session-explained record)
                             (acons host now (remove host (session-explained record) :key #'car :test #'string=)))
                       t))))
        (spawn "explain refusal"
               (lambda ()
                 (ignore-errors
                  (destructuring-bind (tmux socket-flag socket) (session-tmux)
                    (declare (ignore socket-flag))
                    (exec-run (sessions-namespace) name "agent"
                              (list "sh" "-c" +explain-script+ "explain" tmux socket message))))))))))


(defun flow-event (flow)
  (let* ((pod (jget flow "pod"))
         ;; A build's are its session's: its hosts wait for the same answer (multigr8-9ko).
         (name (and pod (or (with-state (and (gethash pod *sessions*) pod)) (build-session pod)))))
    ;; Only the flows of the cluster's own sessions (multigr8-j31).
    (when (and name (not (with-state (let ((record (gethash name *sessions*)))
                                       (and record (session-here-p record))))))
      (setf name nil))
    (when name
      (record-flow name flow)
      (when (explained-flow-p flow)
        (explain-refusal name (string-downcase (flow-host flow)) (jget flow "verdict")
                         (refused-request-reason flow)))
      (when (and (pending-flow-p flow) (not (stale-flow-p flow)))
        (let ((host (string-downcase (flow-host flow))))
          (cond
            ;; Answered already, here or for every session: a replay, or a request
            ;; made before the answer reached its node.
            ((host-answered-p name host))
            ((valid-hostname-p host)
              (updating (record name)
                (unless (assoc host (session-approvals record) :test #'string=)
                  (timeline-add record "approval" (format nil "wants ~A" host))
                  (setf (session-approvals record)
                        (append (session-approvals record) (list (cons host (get-universal-time))))))))
            (t
              ;; No session's hosts can hold it (a name without a dot, which gr8s
              ;; answers in ask mode as it does any): no question for the user, and
              ;; the agent hears at once rather than in a minute.
              (let ((note (format nil "refused ~A: not a hostname" host))
                    (new nil))
                (updating (record name)
                  (unless (find note (session-events record) :key #'third :test #'equal)
                    (timeline-add record "network" note)
                    (setf new t)))
                (when new (ignore-errors (refuse-host name host)))))))))))

(defparameter *pending-flow-seconds* 120
  "A PENDING flow older than this is no question: the node held the connection 60 s
and has let it go. gr8s replays its recent flows to a new watch, so without this a
GUI that restarted asked again about every host requested in the last hours.")

(defun stale-flow-p (flow &optional (now (get-universal-time)))
  (let ((time (parse-iso-time (or (jget flow "time") ""))))
    (and time (> (- now time) *pending-flow-seconds*))))

(defun host-answered-p (name host)
  "True when HOST was allowed or refused for session NAME, or is allowed for all,
by name or by a *. wildcard."
  (let ((claim (with-state (let ((record (session-record name))) (and record (session-claim record))))))
    (flet ((covered (patterns) (some (lambda (pattern) (host-matches-p pattern host)) patterns)))
      (or (covered (approved-hosts claim))
          (member host (refused-hosts claim) :test #'string-equal)
          (covered (global-hosts))))))

(defun set-hosts-everywhere (hosts)
  "Make HOSTS the ones every session may reach, and put them in running sessions'
Gr8Runs at once (multigr8-1aj)."
  (prog1 (set-global-hosts hosts)
    (dolist (claim (with-state (loop for record being the hash-values of *sessions*
                                     when (session-claim record) collect (session-claim record))))
      (ignore-errors (apply-session-hosts (object-name claim) (claim-spec claim) (approved-hosts claim))))))

(defun allow-everywhere (host)
  (let ((host (string-downcase host)))
    (unless (valid-hostname-p host) (bad-request "~S is not a hostname" host))
    (set-hosts-everywhere (append (global-hosts :fresh t) (list host)))))

(defun forget-everywhere (host)
  (set-hosts-everywhere (remove host (global-hosts :fresh t) :test #'string-equal)))

(defun allow-everywhere-answering (host)
  "Allow HOST for every session, and take it off every session's questions."
  (let ((host (string-downcase host)))
    (allow-everywhere host)
    (dolist (name (with-state (loop for record being the hash-values of *sessions*
                                    when (find host (session-approvals record) :key #'car
                                               :test #'host-matches-p)
                                      collect (session-name record))))
      (updating (record name)
        (setf (session-approvals record)
              (remove host (session-approvals record) :key #'car :test #'host-matches-p))))
    "allowed everywhere"))

(defun answer-approval (name host allow)
  (if allow (allow-host name host) (refuse-host name host))
  ;; A wildcard answers every question it covers.
  (updating (record name)
    (setf (session-approvals record)
          (remove host (session-approvals record) :key #'car :test #'host-matches-p)))
  (if allow "allowed" "refused"))

(defparameter *flows-quiet-seconds* 120
  "A flow watch that hears nothing for this long is taken for stalled and reopened: a
namespace with sessions resolves names every few seconds. On 2026-12-01 the GUI's
flow watch went quiet with no error, so no approval reached the inbox
(multigr8-dgg).")

(defparameter *flows-remembered* 20000
  "How many flow lines the GUI remembers, to skip when a reopened watch replays them.
gr8s replays its recent flows, from every node, not in time order: a line is
recognized whole.")

(defvar *seen-flows* (make-hash-table :test 'equal))
(defvar *seen-flow-order* (make-array 0 :adjustable t :fill-pointer t))

(defun new-flow-line-p (line)
  "True the first time LINE, a flow event, is seen among the last *flows-remembered*."
  (with-state
    (unless (gethash line *seen-flows*)
      (setf (gethash line *seen-flows*) t)
      (vector-push-extend line *seen-flow-order*)
      (when (> (length *seen-flow-order*) (* 2 *flows-remembered*))
        ;; Forget the older half at once, rather than one line at a time.
        (let ((forget (- (length *seen-flow-order*) *flows-remembered*)))
          (loop for i below forget do (remhash (aref *seen-flow-order* i) *seen-flows*))
          (replace *seen-flow-order* *seen-flow-order* :start2 forget)
          (setf (fill-pointer *seen-flow-order*) *flows-remembered*)))
      t)))

(defun watch-flows ()
  "Follow the namespace's flow events for as long as the GUI runs, reopening the
watch when it ends, fails or goes quiet. Quiet is a deadline on each read, in this
thread: closing the socket from another left the read waiting, and once the
descriptor was reused, reading another connection's bytes."
  (loop while *running*
        do (handler-case
               (multiple-value-bind (stream socket)
                   (open-connection (api-url *kube* "/") :tls (kube-tls *kube*))
                 (let ((path (flows-path)))
                   (setf (gethash (watch-key path) *watch-seen*) (get-universal-time))
                   (unwind-protect
                        (progn
                          (write-head stream (format nil "GET ~A?watch=true HTTP/1.1" path)
                                      (append `(("Host" . ,(host-header (kube-server *kube*)))
                                                ("Accept" . "application/json"))
                                              (kube-headers *kube*)))
                          (force-output stream)
                          (multiple-value-bind (status headers) (read-status stream)
                            (unless (= status 200)
                              (error 'kube-error :status status :message "flows refused"))
                            (loop with next = (make-line-reader stream headers)
                                  for line = (sb-sys:with-deadline (:seconds *flows-quiet-seconds*)
                                               (funcall next))
                                  while (and line *running*)
                                  when (plusp (length line))
                                    do (setf (gethash (watch-key path) *watch-seen*) (get-universal-time))
                                       (when-let (flow (and (new-flow-line-p line)
                                                            (ignore-errors (parse-json line))))
                                         (flow-event flow)))))
                     (ignore-errors (close stream))
                     (ignore-errors (usocket:socket-close socket)))))
             (sb-sys:deadline-timeout ()
               (log-warn "flows: nothing for ~Ds; reopening" *flows-quiet-seconds*))
             (error (e)
               (log-warn "flows: ~A" e)
               (sleep 10)))))

;;; The housekeeping loop

(defun run-queue ()
  "Start the queued sessions there is room for, on the nodes as they are now."
  (handler-case
      (progn
        (when (queued-sessions-p)
          (dolist (cluster (or *clusters* (list nil)))
            (with-cluster (cluster) (current-capacity :max-age 0))))
        (dolist (name (start-queued (with-state (loop for r being the hash-values of *sessions*
                                                    when (session-claim r) collect (session-claim r)))))
          (log-info "session ~A: started from the queue" name)
          (audit name "start" "started it from the queue")))
    (error (e) (log-warn "queue: ~A" e))))

(defun queued-sessions-p ()
  (with-state (loop for record being the hash-values of *sessions*
                    thereis (equal "queued" (session-state record)))))

(defun housekeeping ()
  (run-queue)
  (ignore-errors (adopt-sessions-into-projects))
  ;; Sessions that can't reach the GUI, with no hook URL, have their events
  ;; followed through the API instead (multigr8-ten).
  (follow-hook-streams)
  (deliver-s3-keys)
  (refresh-pull-secrets)
  (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
    (let ((claim (session-claim record))
          (pod (session-pod record))
          (name (session-name record)))
      (when claim
        (handler-case
            (when-let (action (reconcile-session claim pod))
              (log-info "session ~A: ~A" name (if (eq action :deleted)
                                                   "its unfinished delete finished"
                                                   (format nil "pod ~(~A~)" action))))
          (error (e) (log-warn "session ~A: ~A" name e)))
        (let ((cutoff (- (get-universal-time) +approval-seconds+)))
          (when (some (lambda (a) (< (cdr a) cutoff)) (session-approvals record))
            (updating (r name)
              (setf (session-approvals r) (remove-if (lambda (a) (< (cdr a) cutoff))
                                                     (session-approvals r))))))))))

;;; Spend (multigr8-666.1): what the agent says it spent, an estimate.

(defun parse-spend-report (text)
  "What Claude Code's status line input TEXT says the session spent so far:
{usd, input, output}, tokens when it gives them; NIL without a cost."
  (let* ((report (ignore-errors (parse-json text)))
         (usd (and (hash-table-p report) (jget report "cost" "total_cost_usd"))))
    (when (and (realp usd) (>= usd 0))
      (flet ((count-of (key) (let ((n (jget report "context_window" key))) (if (integerp n) n 0))))
        (obj "usd" (coerce usd 'double-float)
             "input" (count-of "total_input_tokens") "output" (count-of "total_output_tokens"))))))

(defun sum-spend (spends)
  "The dollars of SPENDS, skipping NILs."
  (loop for spend in spends when spend sum (jget spend "usd")))

(defun session-spend-of (record)
  "RECORD's spend: its last report, else what its claim kept."
  (or (session-spend record)
      (let ((kept (and (session-claim record) (annotation (session-claim record) (note "spend")))))
        (and kept (plusp (length kept)) (ignore-errors (parse-json kept))))))

(defparameter +spend-save-seconds+ 300
  "How often a session's spend is written to its claim, for a restarted GUI.")

(defun spend-delta (previous now)
  "What was spent between reports of PREVIOUS and NOW dollars: all of NOW when there
was none before, or when the agent started over and its total fell."
  (if (or (null previous) (< now previous)) now (- now previous)))

(defun day-of (time)
  (subseq (iso-time time) 0 10))

(defun ledger-add (ledger time usd)
  "Add USD to TIME's day, in UTC, in LEDGER (day to dollars)."
  (incf (gethash (day-of time) ledger 0) usd))

(defun ledger-days (ledger now n)
  "The N days up to NOW's, oldest first, each {day, usd}."
  (coerce (loop for i from (1- n) downto 0
                for day = (day-of (- now (* i 86400)))
                collect (obj "day" day "usd" (gethash day ledger 0)))
          'vector))

(defvar *spend-ledger* (make-hash-table :test 'equal) "Day (UTC) to the dollars agents reported spending.")
(defvar *ledger-lock* (bt:make-lock "spend ledger"))
(defvar *ledger-saved* 0)
(defvar *ledger-dirty* '() "Days whose totals changed since the ledger was last written.")

;;; The ledger lives in the cluster, as the PRD keeps durable state: the ConfigMap
;;; multigr8-spend in the sessions' namespace, its data day to dollars.
(defparameter +ledger-config-map+ "multigr8-spend")

(defun ledger-path (&optional name)
  (ns-path (sessions-namespace) "configmaps" name))

(defun save-ledger ()
  "Write the days that changed to the ledger's ConfigMap, every 10 s at most,
making it the first time."
  (with-home
    (when (and *ledger-dirty* (> (- (get-universal-time) *ledger-saved*) 10))
      (let ((data (bt:with-lock-held (*ledger-lock*)
                    (let ((data (obj)))
                      (dolist (day *ledger-dirty* data)
                        (setf (gethash day data) (format nil "~,6F" (gethash day *spend-ledger* 0))))
                      (setf *ledger-dirty* '() *ledger-saved* (get-universal-time))
                      data))))
        (handler-case
            (handler-case (kube-merge-patch (ledger-path +ledger-config-map+) (obj "data" data))
              (kube-error (e)
                (if (eql 404 (kube-error-status e))
                    (kube-request "POST" (ledger-path)
                                  :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                             "metadata" (obj "name" +ledger-config-map+
                                                             "labels" (obj "app.kubernetes.io/managed-by" "multigr8"))
                                             "data" data))
                    (error e))))
          (error (e)
            (log-warn "spend ledger: ~A" e)
            ;; Try those days again next time.
            (bt:with-lock-held (*ledger-lock*)
              (setf *ledger-dirty* (union *ledger-dirty* (alexandria:hash-table-keys data) :test #'equal)))))))))

(defun load-ledger ()
  "Read the ledger from its ConfigMap, if there is one."
  (with-home
    (let ((data (handler-case (jget (kube-request "GET" (ledger-path +ledger-config-map+)) "data")
                  (error () nil))))
      (when (hash-table-p data)
        (bt:with-lock-held (*ledger-lock*)
          (maphash (lambda (day usd)
                     (let ((usd (ignore-errors (let ((*read-eval* nil) (*read-default-float-format* 'double-float)) (read-from-string usd)))))
                       (when (realp usd) (setf (gethash day *spend-ledger*) usd))))
                   data))))))

(defun spend-days (&optional (n 30))
  (bt:with-lock-held (*ledger-lock*) (ledger-days *spend-ledger* (get-universal-time) n)))

(defun record-spend (name text)
  "Keep what session NAME's agent reports it spent, from its status line, and add
what it spent since its last report to today's (multigr8-666.5)."
  (let ((spend (parse-spend-report text))
        (save nil))
    (when spend
      (updating (record name)
        ;; After a restart, the claim's copy is where the last report left off.
        (let ((delta (spend-delta (let ((before (session-spend-of record))) (and before (jget before "usd")))
                                  (jget spend "usd"))))
          (when (plusp delta)
            (bt:with-lock-held (*ledger-lock*)
              (ledger-add *spend-ledger* (get-universal-time) delta)
              (pushnew (day-of (get-universal-time)) *ledger-dirty* :test #'equal))))
        (setf (session-spend record) spend)
        (when (> (- (get-universal-time) (session-spend-saved record)) +spend-save-seconds+)
          (setf (session-spend-saved record) (get-universal-time) save t)))
      (when save
        (ignore-errors
         (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                           (obj "metadata" (obj "annotations" (obj (note "spend") (to-json spend)))))))
      (save-ledger))))

(defun mission-spend (mission)
  "The dollars MISSION's sessions report: the sum of theirs."
  (sum-spend (with-state
               (loop for record being the hash-values of *sessions*
                     for claim = (session-claim record)
                     when (and claim (equal mission (annotation claim (note "mission"))))
                       collect (session-spend-of record)))))

(defun publish-clock-changes ()
  "Tell browsers of states the clock changed, not an event: a session without hooks
that has been quiet too long is now idle, or needs you (multigr8-20k.7); an agent
whose output is no longer recent isn't working (multigr8-dmy.16)."
  (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
    (let ((published (session-published record)))
      (when (and published (session-claim record)
                 (with-state (or (not (equal published (session-state record)))
                                 (not (equal (session-agent-state-published record) (agent-state record))))))
        (changed record published)))))

(defun spawn (name function)
  "Run FUNCTION in a thread called NAME, on the cluster bound now."
  (push (cluster-thread name (lambda ()
                               (handler-case (funcall function)
                                 (error (e) (log-warn "~A stopped: ~A" name e)))))
        *threads*))

(defun start-watches ()
  (setf *running* t)
  (load-ledger)
  ;; Each cluster's sessions, their Pods and their flows (multigr8-j31).
  (dolist (cluster (or *clusters* (list nil)))
    (with-cluster (cluster)
      (let ((namespace (sessions-namespace))
            (query `(("labelSelector" . ,+selector+)))
            (suffix (if (and cluster (not (eq cluster (home-cluster))))
                        (format nil " on ~A" (cluster-name cluster))
                        "")))
        (spawn (format nil "watch claims~A" suffix)
               (lambda () (list-and-watch (ns-path namespace "persistentvolumeclaims") #'claim-event
                                          :query query :running (lambda () *running*)
                                          :on-resync (lambda (items) (reset-kind :claim items))
                                          :on-failure #'note-cluster-failure)))
        (spawn (format nil "watch pods~A" suffix)
               (lambda () (list-and-watch (ns-path namespace "pods") #'pod-event
                                          :query query :running (lambda () *running*)
                                          :on-resync (lambda (items) (reset-kind :pod items)))))
        (when (eq (config-egress *config*) :gr8s)
          (spawn (format nil "watch flows~A" suffix) #'watch-flows)))))
  (progn
    (spawn "AgentSession controller" #'watch-agent-sessions)
    (spawn "watch missions" #'watch-missions)
    (spawn "watch projects" #'watch-projects)
    (spawn "mission counts" #'report-missions-loop)
    ;; Each second: live lines held back, and states the clock changes (silence,
    ;; stuck) as soon as they do.
    (spawn "live lines" (lambda () (loop while *running*
                                             do (flush-live-lines) (publish-clock-changes)
                                                ;; A slot freed: fill it now, not at the next housekeeping.
                                                ;; A usage window reset: held sessions may start.
                                                (when (expire-usage)
                                                  (setf *queue-due* t)
                                                  (publish "usage" (usage-json)))
                                                (when (shiftf *queue-due* nil) (run-queue))
                                                (save-ledger)
                                                (handler-case (check-health)
                                                  (error (e) (log-warn "health: ~A" e)))
                                                (sleep 1))))
    (spawn "housekeeping"
           (lambda () (loop while *running*
                            do (handler-case (progn (housekeeping) (publish-clock-changes)
                                                    (report-agent-sessions) (delete-discarded-sessions)
                                                    (keep-new-logins))
                                 (error (e) (log-warn "housekeeping: ~A" e)))
                               (sleep 20))))))

(defun keep-new-logins ()
  "Keep the login of each session started to log an agent in, once the agent has
logged in there (multigr8-ark): no Save to find. Only a login file newer than the
login stored is kept, so a login session left from before, whose tokens gr8s has
since refreshed past, can't put its stale ones back."
  (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
    (let* ((claim (session-claim record))
           (agent (and claim (jget (claim-spec claim) "login")))
           (login (and (stringp agent) (login-spec agent)))
           (name (session-name record)))
      (when (and login (equal "Running" (jget (session-pod record) "status" "phase")))
        (handler-case
            (multiple-value-bind (output failure)
                (exec-run (sessions-namespace) name "agent"
                          (list "sh" "-c" "stat -c %Y \"$1\" && cat \"$1\"" "keep"
                                (format nil "~A/~A" +home+ (getf login :file)))
                          :max 65536)
              (let* ((newline (and (not failure) (position #\Newline output)))
                     (written (and newline (ignore-errors (parse-integer output :end newline))))
                     (text (and newline (subseq output (1+ newline))))
                     (access (and text (ignore-errors (login-file-tokens agent text))))
                     (stored (kube-request "GET" (ns-path (sessions-namespace) "secrets" (login-secret-name agent))
                                           :not-found nil))
                     (stored-at (and stored (parse-iso-time (jget stored "metadata" "creationTimestamp")))))
                ;; Unix seconds against universal time: the file is newer than the Secret.
                (when (and written access (not (equal access +stand-in-login-token+))
                           (or (null stored-at) (> (+ written (encode-universal-time 0 0 0 1 1 1970 0)) stored-at)))
                  (save-login agent name)
                  (publish "login-saved" (obj "agent" agent "session" name)))))
          (error (e) (log-warn "session ~A: keeping ~A's login: ~A" name agent e)))))))

(defun stop-watches ()
  (setf *running* nil))

;;; Search everywhere (multigr8-uuz.4): what each session's title, brief, timeline,
;;; live line, last screen, changed files and agent's last message say, searched in
;;; memory; each is already bounded per session.

(defun snippet (text at length)
  "Up to 160 characters of TEXT around the LENGTH characters at AT, on one line."
  (let* ((start (max 0 (- at 60)))
         (end (min (length text) (+ at length 100))))
    (substitute #\Space #\Newline
                (format nil "~:[~;…~]~A~:[~;…~]" (plusp start) (subseq text start end) (< end (length text))))))

(defun record-matches (record query)
  "Where RECORD's text holds QUERY (lowercase): each {where, snippet}."
  (let ((matches '())
        (claim (session-claim record)))
    (flet ((look (where text)
             (when (and (stringp text) (plusp (length text)))
               (let ((at (search query (string-downcase text))))
                 (when at (push (obj "where" where "snippet" (snippet text at (length query))) matches))))))
      (when claim
        (look "title" (annotation claim (note "title")))
        (look "brief" (annotation claim (note "prompt"))))
      (look "doing" (session-doing record))
      (look "message" (session-hook-detail record))
      (look "screen" (session-screen record))
      (dolist (event (session-events record))
        (look "timeline" (third event)))
      (let ((summary (session-summary-cache record)))
        (when summary
          (look "files" (format nil "~{~A~^ ~}" (map 'list (lambda (f) (jget f "path")) (jget summary "files")))))))
    (nreverse matches)))

(defun search-sessions (query &key (limit 50))
  "Sessions whose text holds QUERY, at most LIMIT matches: {session, title, where,
snippet}, the most recently changed sessions first."
  (let ((query (string-downcase (string-trim " " (or query "")))))
    (when (< (length query) 2) (bad-request "search for two letters or more"))
    (let ((records (sort (with-state (alexandria:hash-table-values *sessions*)) #'>
                         :key (lambda (r) (or (session-since r) 0)))))
      (coerce (loop with found = 0
                    for record in records
                    for matches = (with-state (record-matches record query))
                    nconc (loop for match in matches
                                while (< found limit)
                                do (incf found)
                                collect (let ((title (and (session-claim record)
                                                          (annotation (session-claim record) (note "title")))))
                                          (setf (gethash "session" match) (session-name record)
                                                (gethash "title" match) (if (plusp (length (or title ""))) title (session-name record)))
                                          match))
                    until (>= found limit))
              'vector))))
