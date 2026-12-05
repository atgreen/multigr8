;;;; Templates (docs/prd.md, Phase 10; multigr8-uuz.1): a session or mission kept to
;;;; make again in one step. All of them are in one ConfigMap, multigr8-templates in
;;;; the sessions' namespace, a key per template holding {kind, name, spec}: durable
;;;; state in the cluster, and one object for RBAC to name.

(in-package #:multigr8)

(defparameter +templates-config-map+ "multigr8-templates")

(defparameter +session-template-fields+
  '("agent" "repo" "base" "title" "prompt" "hosts" "size" "image"))

(defparameter +mission-template-fields+
  '("brief" "strategy" "items" "n" "agent" "repo" "base" "hosts" "size"
    "priority" "maxRunning" "parallel" "usageCeiling" "schedule" "image"))

(defun keep-fields (spec fields)
  (let ((kept (obj)))
    (dolist (field fields kept)
      (multiple-value-bind (value present) (gethash field spec)
        (when (and present (not (eq value :null)))
          (setf (gethash field kept) value))))))

(defun session-template (spec)
  "What a template keeps of session SPEC: what it does, not this session's branch,
schedule or state."
  (keep-fields spec +session-template-fields+))

(defun mission-template (spec)
  (keep-fields spec +mission-template-fields+))

(defun template-key (name)
  "The ConfigMap key of template NAME."
  (let ((key (slug name :max 60)))
    (when (zerop (length key)) (bad-request "a template needs a name of letters or digits"))
    key))

(defun validate-template (template)
  "Check TEMPLATE {kind, name, spec} as what it makes would be checked."
  (let ((kind (jget template "kind")) (spec (jget template "spec")))
    (unless (hash-table-p spec) (bad-request "a template needs a spec"))
    (cond ((equal kind "session") (validate-spec (alexandria:copy-hash-table spec)))
          ((equal kind "mission") (validate-mission spec))
          (t (bad-request "a template is of a session or a mission")))
    template))

(defun templates-path () (ns-path (sessions-namespace) "configmaps" +templates-config-map+))

(defun read-templates ()
  "The templates, by key."
  (with-home
    (let ((data (handler-case (jget (kube-request "GET" (templates-path)) "data")
                  (kube-error (e) (if (eql 404 (kube-error-status e)) nil (error e))))))
      (let ((templates (obj)))
        (when (hash-table-p data)
          (maphash (lambda (key json)
                     (let ((template (ignore-errors (parse-json json))))
                       (when (hash-table-p template) (setf (gethash key templates) template))))
                   data))
        templates))))

(defun templates-json ()
  (let ((templates (read-templates)))
    (coerce (sort (loop for key being the hash-keys of templates using (hash-value template)
                        collect (obj "key" key "name" (jget template "name") "kind" (jget template "kind")
                                     "spec" (jget template "spec")))
                  #'string< :key (lambda (t1) (jget t1 "key")))
            'vector)))

(defun save-template (name kind spec)
  "Keep SPEC, of a session or mission (KIND), as template NAME; its key."
  (with-home
    (let* ((key (template-key name))
           (template (validate-template
                      (obj "kind" kind "name" name
                           "spec" (if (equal kind "mission") (mission-template spec) (session-template spec)))))
           (data (obj key (to-json template))))
      (handler-case (kube-merge-patch (templates-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +templates-config-map+
                                                   "labels" (obj "app.kubernetes.io/managed-by" "multigr8"))
                                   "data" data))))
      key)))

(defun delete-template (key)
  (with-home
    (kube-merge-patch (templates-path) (obj "data" (obj key :null)))
    (obj "deleted" key)))

(defun use-template (key)
  "Make what template KEY keeps: {kind, name}."
  (let ((template (or (gethash key (read-templates)) (bad-request "no template ~A" key))))
    (let ((spec (alexandria:copy-hash-table (jget template "spec"))))
      (if (equal (jget template "kind") "mission")
          (obj "kind" "mission" "name" (create-mission spec))
          (obj "kind" "session" "name" (create-session spec))))))

(defun template-source (kind name)
  "The spec of session or mission NAME, to keep as a template."
  (if (equal kind "mission")
      (or (jget (with-state (gethash name *missions*)) "spec") (bad-request "no mission ~A" name))
      (let ((record (or (session-record name) (bad-request "no session ~A" name))))
        (claim-spec (session-claim record)))))
