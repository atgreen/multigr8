;;;; AgentSession: a session declared as a Kubernetes object.
;;;;
;;;;   apiVersion: multigr8.gr8s.io/v1alpha1
;;;;   kind: AgentSession
;;;;   metadata: {name: fix-flaky-test, namespace: multigr8-agents}
;;;;   spec: {agent: claude, repo: https://github.com/o/r, branch: x, prompt: ...,
;;;;          hosts: [...], size: large, startAt: 2026-12-01T09:00:00Z, running: true}
;;;;
;;;; The GUI's controller makes and runs the session, stops and starts it as
;;;; spec.running says, deletes it with the object, and reports in status. A
;;;; session made this way shows in the GUI like any other; its claim is owned
;;;; by the object, so Kubernetes removes it even while the GUI is down.

(in-package #:multigr8)

(defparameter +agent-session-group+ "multigr8.gr8s.io")
(defparameter +agent-session-version+ "v1alpha1")

(defun agent-sessions-path (&optional name subresource)
  (format nil "~A~@[/~A~]"
          (group-path +agent-session-group+ +agent-session-version+ (sessions-namespace)
                      "agentsessions" name)
          subresource))

(defun agent-session-session-name (object)
  "The session an AgentSession makes: its name, as a session name."
  (format nil "s-~A" (slug (object-name object) :max 50)))

(defun agent-session-spec (object)
  "The session spec an AgentSession asks for."
  (let ((spec (or (jget object "spec") (obj))))
    (obj "agent" (or (jget spec "agent") "claude")
         "repo" (or (jget spec "repo") "")
         "branch" (or (jget spec "branch") "")
         "base" (or (jget spec "base") "")
         "title" (or (jget spec "title") (object-name object))
         "prompt" (or (jget spec "prompt") "")
         "hosts" (or (jget spec "hosts") #())
         "size" (or (jget spec "size") "")
         "startAt" (or (jget spec "startAt") "")
         "agentSession" (object-name object))))

(defun agent-session-wants-running-p (object)
  (not (eq nil (multiple-value-bind (value present) (gethash "running" (or (jget object "spec") (obj)))
                 (if present value t)))))

(defun agent-session-status (object)
  "The status to report for OBJECT, from its session as the GUI sees it."
  (let* ((name (agent-session-session-name object))
         (record (session-record name)))
    (if (and record (session-claim record))
        (let ((json (session-json record)))
          (obj "session" name "state" (jget json "state")
               "message" (or (jget json "detail") :null)
               "node" (or (jget json "node") :null)
               "observedGeneration" (or (jget object "metadata" "generation") 0)))
        (obj "session" name "state" "pending" "message" :null
             "observedGeneration" (or (jget object "metadata" "generation") 0)))))

(defun report-agent-session (object)
  (let ((status (agent-session-status object)))
    (unless (equalp (to-json status) (to-json (or (jget object "status") (obj))))
      (handler-case
          (kube-merge-patch (agent-sessions-path (object-name object) "status") (obj "status" status))
        (error (e) (log-warn "AgentSession ~A status: ~A" (object-name object) e))))))

(defun reconcile-agent-session (type object)
  "Bring OBJECT's session in line with it."
  (let* ((name (agent-session-session-name object))
         (claim (get-claim name)))
    (cond ((string= type "DELETED")
           (when claim (delete-session name)))
          ((jget object "metadata" "deletionTimestamp"))
          ((null claim)
           (handler-case
               (create-session (agent-session-spec object) :name name :owner object
                                                          :start (agent-session-wants-running-p object))
             (bad-request (e)
               (kube-merge-patch (agent-sessions-path (object-name object) "status")
                                 (obj "status" (obj "session" name "state" "invalid"
                                                    "message" (bad-request-message e)))))))
          (t
           (let ((desired (annotation claim (note "desired")))
                 (wanted (agent-session-wants-running-p object)))
             (cond ((and wanted (equal desired "stopped")) (start-session name))
                   ((and (not wanted) (member desired '("running" "queued") :test #'equal))
                    (stop-session name))))))
    (unless (string= type "DELETED")
      (report-agent-session object))))

(defvar *agent-sessions* (make-hash-table :test 'equal)
  "The AgentSessions last seen, by name, for status reports.")

(defun agent-session-event (type object)
  (if (string= type "DELETED")
      (remhash (object-name object) *agent-sessions*)
      (setf (gethash (object-name object) *agent-sessions*) object))
  (handler-case (reconcile-agent-session type object)
    (error (e) (log-warn "AgentSession ~A: ~A" (object-name object) e))))

(defun report-agent-sessions ()
  "Refresh every AgentSession's status (from housekeeping)."
  (loop for object being the hash-values of *agent-sessions*
        do (report-agent-session object)))

(defvar *resource-recheck-seconds* 60
  "How often the GUI looks again for a resource that isn't installed: Missions and
AgentSessions turn on without a restart once it is (MULTIGR8_RECHECK_SECONDS, for tests).")

(defun watch-agent-sessions ()
  "Run the controller while the AgentSession resource is installed, and look for it
again every *RESOURCE-RECHECK-SECONDS* while it isn't."
  (let ((off nil))
    (loop while *running*
          do (handler-case
                 (progn
                   (kube-request "GET" (agent-sessions-path) :query '(("limit" . "1")))
                   (when off
                     (log-info "AgentSession controller on: the resource is installed")
                     (setf off nil))
                   (list-and-watch (agent-sessions-path) #'agent-session-event
                                   :running (lambda () *running*)))
               (kube-error (e)
                 (if (member (kube-error-status e) '(403 404))
                     (progn (unless off
                              (log-info "AgentSession controller off: ~A; looking again every ~D s"
                                        (kube-error-message e) *resource-recheck-seconds*))
                            (setf off t)
                            (sleep *resource-recheck-seconds*))
                     (progn (log-warn "AgentSessions: ~A" e) (sleep 10))))))))
