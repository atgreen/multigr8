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
;;;; (parallel), n on the brief (bestOf), or one (solo). It makes each once,
;;;; recording it in status.made, so a session the user deletes stays deleted, and it
;;;; deletes them with the mission. status.counts follows their states.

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

(defun report-dirty-missions ()
  "Write status.counts of each mission a session change touched since the last time."
  (dolist (mission (take-dirty-missions))
    (let ((object (with-state (gethash mission *missions*))))
      (when object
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
