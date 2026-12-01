;;;; Missions: a goal with sessions working on it (docs/prd.md, Phase 2).
;;;;
;;;;   apiVersion: multigr8.gr8s.io/v1alpha1
;;;;   kind: Mission
;;;;   metadata: {name: flaky-tests, namespace: multigr8-agents}
;;;;   spec: {brief: Fix the flaky tests, strategy: parallel, items: [...],
;;;;          agent: claude, repo: https://github.com/o/r, hosts: [...], size: large}
;;;;
;;;; A session belongs to a mission by its label multigr8.gr8s.io/mission. The GUI
;;;; keeps every Mission it sees, as the browser groups sessions by them; its
;;;; controller (multigr8-bl1.2) makes the sessions a mission asks for.

(in-package #:multigr8)

(defvar *missions* (make-hash-table :test 'equal)
  "The Missions last seen, by name.")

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

(defun mission-event (type object)
  (let ((name (object-name object)))
    (if (string= type "DELETED")
        (progn (with-state (remhash name *missions*))
               (publish "mission-removed" (obj "name" name)))
        (progn (with-state (setf (gethash name *missions*) object))
               (publish "mission" (mission-json object))))))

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
