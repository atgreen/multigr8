;;;; Projects (docs/prd.md, Phase 11; multigr8-kdw.1): a project owns a namespace of
;;;; its own, mg8-NAME, where its sessions' agents run what they need (a database, a
;;;; service, an image they only have as an image), as the project's ServiceAccount.
;;;;
;;;; A Project (multigr8.gr8s.io/v1alpha1) sits beside the Missions in the sessions'
;;;; namespace: the first session on a repository makes its project, and New project
;;;; makes one without. The GUI reconciles each into its namespace (Pod Security
;;;; baseline, as VMs need; a quota, a NetworkPolicy keeping it to itself and the sessions), a
;;;; ServiceAccount, agent, and a RoleBinding to the install's ClusterRole
;;;; multigr8-project-agent: namespace-admin less RBAC and less reading Secrets, and
;;;; KubeVirt VMs.
;;;; Sessions stay in the sessions' namespace: in the project's, an agent could
;;;; exec into its siblings or read the stored logins. A finalizer takes the
;;;; namespace when the Project goes.

(in-package #:multigr8)

(defvar *projects* (make-hash-table :test 'equal)
  "The Projects, by name, as the watch last saw them.")

(defvar *projects-off* nil
  "Why Projects are off, the API's words, while the Project resource isn't installed.")

(defparameter +label-project+ "multigr8.gr8s.io/project")
(defparameter +project-agent-role+ "multigr8-project-agent"
  "The install's ClusterRole a project's ServiceAccount is bound to in its namespace.")
(defparameter +project-finalizer+ "multigr8.gr8s.io/namespace")

(defun projects-path (&optional name)
  (group-path +agent-session-group+ +agent-session-version+ (sessions-namespace) "projects" name))

(defun validate-project-name (name)
  (unless (and (stringp name) (< 0 (length name) 51)
               (every (lambda (c) (or (char<= #\a c #\z) (char<= #\0 c #\9) (char= c #\-))) name)
               (alpha-char-p (char name 0)) (char/= (char name (1- (length name))) #\-))
    (bad-request "a project's name is lowercase letters, digits and dashes, starting with a letter, at most 50"))
  name)

(defun repo-identity (repo)
  "REPO as host/owner/name, the host in lowercase, without a user or .git: the same
for every URL of one repository, and different for one name on two hosts; NIL for none."
  (let ((project (repo-project repo))
        (host (ignore-errors (nth-value 1 (parse-url repo)))))
    (and project (plusp (length (or host "")))
         (let ((host (string-downcase (subseq host (1+ (or (position #\@ host :from-end t) -1))))))
           (format nil "~A/~A" host project)))))

(defun repo-project-holder (repo)
  "The name of the project that already holds REPO, or NIL. Its name needn't be the one
REPO would be given: \"New project\" names one as the operator likes (multigr8-43d)."
  (let ((identity (repo-identity repo)))
    (and identity
         (with-state
           (loop for name being the hash-keys of *projects* using (hash-value object)
                 when (equal identity (repo-identity (jget object "spec" "repo")))
                   return name)))))

(defun project-name-for-repo (repo)
  "The project a repository's sessions are in: the one holding it, else one named for
its owner and name, or with its host too when another host's repository has that."
  (or (repo-project-holder repo)
      (flet ((name (text) (let ((name (and text (slug text :max 50)))) (and (plusp (length name)) name))))
        (let ((short (name (repo-project repo))))
          (if (and short (with-state (gethash short *projects*)))
              (or (name (repo-identity repo)) short)
              short)))))

(defun project-namespace (name)
  "NAME's namespace: the install's prefix (mg8-) and NAME, or, past 63 characters,
cut short with a digest of NAME."
  (let ((namespace (format nil "~A~A" (config-project-prefix *config*) name)))
    (if (<= (length namespace) 63)
        namespace
        (format nil "~A-~A" (string-right-trim "-" (subseq namespace 0 54)) (subseq (hex (sha256 name)) 0 8)))))

(defun project-object (name spec)
  "The Project NAME, from SPEC's fields."
  (flet ((field (key) (let ((value (jget spec key))) (if (or (null value) (equal value "")) :omit value))))
    (obj "apiVersion" (format nil "~A/~A" +agent-session-group+ +agent-session-version+) "kind" "Project"
         "metadata" (obj "name" name "labels" (obj +label-managed+ "multigr8"))
         "spec" (obj "title" (field "title") "repo" (field "repo") "agent" (field "agent")
                     "size" (field "size") "image" (field "image")
                     "hosts" (if (jlist spec "hosts") (coerce (jlist spec "hosts") 'vector) :omit)
                     "archived" (if (jget spec "archived") t :omit)))))

(defparameter +label-install+ "multigr8.gr8s.io/install"
  "On a project's namespace: the sessions' namespace of the install it is for.")

(defun namespace-owner (namespace)
  "The sessions' namespace of the install NAMESPACE, a Namespace object, is for: its
label, or for one an older GUI made, whose Gr8Runs it lets in; NIL for none.
An install acts only on its own: namespace names are cluster-wide, and another's
holds another person's work (multigr8-ejs)."
  (flet ((present (value) (and (stringp value) (plusp (length value)) value)))
    (and namespace
         (or (present (label namespace +label-install+))
             (present (annotation namespace "gr8.gr8s.io/gr8runs-from"))))))

(defun project-namespace-mine-p (namespace)
  "True when NAMESPACE, a name, isn't there yet or is this install's."
  (let ((object (kube-request "GET" (format nil "/api/v1/namespaces/~A" namespace) :not-found nil)))
    (or (null object) (equal (namespace-owner object) (sessions-namespace)))))

(defun project-objects (project)
  "What PROJECT's namespace holds of the GUI's: (path object) pairs, in the order made."
  (let* ((name (object-name project))
         (namespace (project-namespace name))
         (labels (obj +label-managed+ "multigr8" +label-project+ name)))
    (list
     (list (format nil "/api/v1/namespaces/~A" namespace)
           (obj "apiVersion" "v1" "kind" "Namespace"
                "metadata" (obj "name" namespace
                                ;; The sessions' Gr8Runs may act as its ServiceAccount (multigr8-kdw.2).
                                "annotations" (obj "gr8.gr8s.io/gr8runs-from" (sessions-namespace))
                                "labels" (obj +label-managed+ "multigr8" +label-project+ name
                                              +label-install+ (sessions-namespace)
                                              ;; Baseline, not restricted: KubeVirt's launcher
                                              ;; Pod needs it, so agents can run VMs (multigr8-617).
                                              "pod-security.kubernetes.io/enforce" "baseline"
                                              "pod-security.kubernetes.io/warn" "baseline"))))
     (list (ns-path namespace "serviceaccounts" "agent")
           (obj "apiVersion" "v1" "kind" "ServiceAccount"
                "metadata" (obj "name" "agent" "namespace" namespace "labels" labels)
                ;; Sessions get its token through gr8s, never mounted (multigr8-kdw.2).
                "automountServiceAccountToken" nil))
     (list (group-path "rbac.authorization.k8s.io" "v1" namespace "rolebindings" "agent")
           (obj "apiVersion" "rbac.authorization.k8s.io/v1" "kind" "RoleBinding"
                "metadata" (obj "name" "agent" "namespace" namespace "labels" labels)
                "roleRef" (obj "apiGroup" "rbac.authorization.k8s.io" "kind" "ClusterRole"
                               "name" +project-agent-role+)
                "subjects" (arr (obj "kind" "ServiceAccount" "name" "agent" "namespace" namespace))))
     (list (ns-path namespace "resourcequotas" "agent")
           (obj "apiVersion" "v1" "kind" "ResourceQuota"
                "metadata" (obj "name" "agent" "namespace" namespace "labels" labels)
                "spec" (obj "hard" (obj "pods" "20" "requests.cpu" "4" "requests.memory" "8Gi"
                                        "limits.cpu" "8" "limits.memory" "16Gi"
                                        "persistentvolumeclaims" "10" "requests.storage" "50Gi"))))
     (list (group-path "networking.k8s.io" "v1" namespace "networkpolicies" "project")
           (obj "apiVersion" "networking.k8s.io/v1" "kind" "NetworkPolicy"
                "metadata" (obj "name" "project" "namespace" namespace "labels" labels)
                "spec" (obj "podSelector" (obj)
                            "policyTypes" (arr "Ingress" "Egress")
                            ;; Reached by its own Pods and the sessions; reaching its own
                            ;; Pods and DNS, nothing further.
                            "ingress" (arr (obj "from" (arr (obj "podSelector" (obj))
                                                            (obj "namespaceSelector"
                                                                 (obj "matchLabels"
                                                                      (obj "kubernetes.io/metadata.name"
                                                                           (sessions-namespace)))))))
                            "egress" (arr (obj "to" (arr (obj "podSelector" (obj))))
                                          (obj "ports" (arr (obj "protocol" "UDP" "port" 53)
                                                            (obj "protocol" "TCP" "port" 53))))))))))

;;; Reconciling

(defun project-default-image (name)
  "Project NAME's default image, or NIL."
  (and (stringp name) (plusp (length name))
       (let ((image (jget (with-state (gethash name *projects*)) "spec" "image")))
         (and (stringp image) (plusp (length image)) image))))

(defun project-json (object)
  (let ((spec (or (jget object "spec") (obj))) (name (object-name object)))
    (obj "name" name
         "title" (or (jget spec "title") (repo-identity (jget spec "repo")) name)
         "repo" (or (jget spec "repo") :null)
         "namespace" (project-namespace name)
         "archived" (and (jget spec "archived") t)
         "deleting" (and (jget object "metadata" "deletionTimestamp") t)
         "phase" (or (jget object "status" "phase") :null)
         "problem" (or (jget object "status" "message") :null))))

(defun projects-json ()
  (coerce (sort (with-state (mapcar #'project-json (alexandria:hash-table-values *projects*)))
                #'string< :key (lambda (p) (jget p "name")))
          'vector))

(defun project-finalizers (object)
  (coerce (or (jget object "metadata" "finalizers") #()) 'list))

(defun scale-project-workloads (namespace archived)
  "Scale NAMESPACE's Deployments and StatefulSets to zero when ARCHIVED, keeping how
many each had; back to that when not."
  (dolist (resource '("deployments" "statefulsets"))
    (let ((list (ignore-errors (kube-request "GET" (group-path "apps" "v1" namespace resource) :not-found nil))))
      (loop for item across (or (jget list "items") #())
            for replicas = (jget item "spec" "replicas")
            for kept = (annotation item (note "replicas"))
            do (ignore-errors
                (cond ((and archived (integerp replicas) (plusp replicas))
                       (kube-merge-patch (group-path "apps" "v1" namespace resource (object-name item))
                                         (obj "metadata" (obj "annotations" (obj (note "replicas") (princ-to-string replicas)))
                                              "spec" (obj "replicas" 0))))
                      ((and (not archived) kept (eql replicas 0))
                       (kube-merge-patch (group-path "apps" "v1" namespace resource (object-name item))
                                         (obj "metadata" (obj "annotations" (obj (note "replicas") :null))
                                              "spec" (obj "replicas" (parse-integer kept :junk-allowed t)))))))))))

(defun project-session-names (name)
  "The sessions in project NAME."
  (with-state
    (loop for record being the hash-values of *sessions*
          for claim = (session-claim record)
          when (and claim (equal name (session-project-name claim)))
            collect (session-name record))))

(defun session-project-name (claim)
  "The project CLAIM's session is in: the one it was made in, else its repository's."
  (let ((noted (annotation claim (note "project"))))
    (if (plusp (length (or noted ""))) noted (project-name-for-repo (annotation claim (note "repo"))))))

(defun reconcile-project (object)
  "Make OBJECT's namespace and what is in it as it should be, or take them away as it goes."
  (let* ((name (object-name object))
         (namespace (project-namespace name))
         (archived (jget object "spec" "archived")))
    (if (jget object "metadata" "deletionTimestamp")
        (when (member +project-finalizer+ (project-finalizers object) :test #'equal)
          (with-cluster ((project-cluster name))
            (if (project-namespace-mine-p namespace)
                (ignore-errors (kube-request "DELETE" (format nil "/api/v1/namespaces/~A" namespace) :not-found nil))
                (log-warn "project ~A: namespace ~A is another install's; leaving it" name namespace)))
          (kube-merge-patch (projects-path name)
                            (obj "metadata" (obj "finalizers"
                                                 (coerce (remove +project-finalizer+ (project-finalizers object)
                                                                 :test #'equal)
                                                         'vector))))
          (log-info "project ~A: namespace ~A goes with it" name namespace))
        ;; Its namespace is on the cluster its sessions start on (multigr8-j31.2).
        (if (not (with-cluster ((project-cluster name)) (project-namespace-mine-p namespace)))
            (progn
              (log-warn "project ~A: namespace ~A is another install's" name namespace)
              (ignore-errors
               (kube-merge-patch (format nil "~A/status" (projects-path name))
                                 (obj "status" (obj "phase" "Conflict" "namespace" namespace
                                                    "message" (format nil "The namespace ~A is another install's: give this install its own MULTIGR8_PROJECT_PREFIX." namespace)
                                                    "observedGeneration" (or (jget object "metadata" "generation") 1))))))
        (progn
          (unless (member +project-finalizer+ (project-finalizers object) :test #'equal)
            (kube-merge-patch (projects-path name)
                              (obj "metadata" (obj "finalizers"
                                                   (coerce (cons +project-finalizer+ (project-finalizers object)) 'vector)))))
          (with-cluster ((project-cluster name))
            (loop for (path object) in (project-objects object)
                  do (kube-apply path object))
            ;; Its bucket in the cluster's S3 service, when there is one (multigr8-kdw.12).
            (when (s3-enabled-p)
              (handler-case (ensure-project-bucket name)
                (error (e) (log-warn "project ~A: no bucket: ~A" name e))))
            (scale-project-workloads namespace archived))
          (when archived
            (dolist (session (project-session-names name))
              (unless (member (ignore-errors (session-state (session-record session))) '("stopped" "failed") :test #'equal)
                (ignore-errors (stop-session session)))))
          (let ((phase (if archived "Archived" "Active")))
            (ignore-errors
             (kube-merge-patch (format nil "~A/status" (projects-path name))
                               (obj "status" (obj "phase" phase "namespace" namespace "message" :null
                                                  "observedGeneration" (or (jget object "metadata" "generation") 1)))))))))))

(defvar *reconciled-projects* (make-hash-table :test 'equal :synchronized t)
  "Projects this GUI has reconciled since it started: each is once, whatever its status
says, so a newer GUI brings what an older one made up to date.")

(defun project-current-p (object)
  "True when OBJECT's namespace was reconciled, by this GUI, for its spec as it is: a
change of the GUI's own (its finalizer, its status) isn't one to act on again."
  (and (gethash (object-name object) *reconciled-projects*)
       (not (jget object "metadata" "deletionTimestamp"))
       (member +project-finalizer+ (project-finalizers object) :test #'equal)
       (eql (jget object "status" "observedGeneration") (or (jget object "metadata" "generation") 1))))

(defun project-event (type object)
  (let ((name (object-name object)))
    (if (string= type "DELETED")
        (progn (with-state (remhash name *projects*))
               (publish "project-removed" (obj "name" name)))
        (progn (with-state (setf (gethash name *projects*) object))
               (publish "project" (project-json object))
               (unless (project-current-p object)
                 (handler-case (progn (reconcile-project object)
                                      (setf (gethash name *reconciled-projects*) t))
                   (error (e) (log-warn "project ~A: ~A" name e))))))))

(defun reset-projects (items)
  (let ((names (mapcar #'object-name items)))
    (with-state
      (loop for name in (alexandria:hash-table-keys *projects*)
            unless (member name names :test #'equal)
              do (remhash name *projects*)))))

(defun watch-projects ()
  "Follow Projects while the resource is installed; look for it again every
*RESOURCE-RECHECK-SECONDS* while it isn't."
  (loop while *running*
        do (handler-case
               (progn
                 (kube-request "GET" (projects-path) :query '(("limit" . "1")))
                 (when *projects-off*
                   (log-info "Projects on: the Project resource is installed")
                   (setf *projects-off* nil))
                 (list-and-watch (projects-path) #'project-event
                                 :running (lambda () *running*) :on-resync #'reset-projects))
             (kube-error (e)
               (if (member (kube-error-status e) '(403 404))
                   (progn (unless *projects-off*
                            (log-info "Projects off: ~A; looking again every ~D s"
                                      (kube-error-message e) *resource-recheck-seconds*))
                          (setf *projects-off* (kube-error-message e))
                          (sleep *resource-recheck-seconds*))
                   (progn (log-warn "Projects: ~A" e) (sleep 10)))))))

(defun adopt-sessions-into-projects ()
  "Make the project of each session's repository that has none yet (multigr8-kdw.1)."
  (unless *projects-off*
    (let ((repos (with-state (loop for record being the hash-values of *sessions*
                                   for claim = (session-claim record)
                                   when claim collect (annotation claim (note "repo"))))))
      (dolist (repo (remove-duplicates (remove-if (lambda (r) (zerop (length (or r "")))) repos) :test #'equal))
        (ensure-project-for-repo repo)))))

;;; Making and changing projects

(defun create-project (spec)
  "Make the Project SPEC names; its name."
  (when *projects-off* (bad-request "Projects need the Project resource on the cluster: kubectl apply -f deploy/crd.yaml"))
  (let ((name (validate-project-name (or (jget spec "name") (project-name-for-repo (or (jget spec "repo") ""))))))
    (when (with-state (gethash name *projects*)) (bad-request "there is a project ~A already" name))
    (let ((holder (repo-project-holder (jget spec "repo"))))
      (when holder (bad-request "project ~A holds ~A already" holder (repo-identity (jget spec "repo")))))
    (let ((made (kube-request "POST" (projects-path) :body (project-object name spec))))
      (project-event "ADDED" made))
    name))

(defun ensure-project-for-repo (repo)
  "Make REPO's project if it isn't there yet; its name, or NIL without one."
  (let ((name (project-name-for-repo (or repo ""))))
    (when (and name (not *projects-off*) (not (with-state (gethash name *projects*))))
      (handler-case (create-project (obj "name" name "repo" repo))
        (error (e) (log-warn "project ~A: ~A" name e))))
    name))

(defun spec-project (spec)
  "The project a new session from SPEC goes in: the one it names, which must be there
and open, else its repository's, made with its first session (multigr8-kdw.1); NIL
for none."
  (let ((named (or (jget spec "project") "")))
    (cond ((plusp (length named))
           (unless *projects-off*
             (let ((object (with-state (gethash named *projects*))))
               (cond ((null object) (bad-request "no project ~A" named))
                     ((jget object "metadata" "deletionTimestamp")
                      (bad-request "project ~A is being deleted" named))
                     ((jget object "spec" "archived")
                      (bad-request "project ~A is archived: unarchive it to start sessions in it" named)))))
           named)
          (t (ensure-project-for-repo (jget spec "repo"))))))

(defun set-project-archived (name archived)
  (unless (with-state (gethash name *projects*)) (bad-request "no project ~A" name))
  (kube-merge-patch (projects-path name) (obj "spec" (obj "archived" (if archived t :null))))
  (obj "name" name "archived" (and archived t)))

(defun delete-project (name)
  (unless (with-state (gethash name *projects*)) (bad-request "no project ~A" name))
  (kube-request "DELETE" (projects-path name))
  (obj "name" name "deleting" t))

(defun project-contents (name)
  "What project NAME's namespace holds, kind by kind, for Delete to list before it goes."
  (with-cluster ((project-cluster name))
    (let ((namespace (project-namespace name)))
      (obj "namespace" namespace
           "objects" (coerce
                      (loop for (label path) in `(("Pods" ,(ns-path namespace "pods"))
                                                  ("Deployments" ,(group-path "apps" "v1" namespace "deployments"))
                                                  ("StatefulSets" ,(group-path "apps" "v1" namespace "statefulsets"))
                                                  ("Jobs" ,(group-path "batch" "v1" namespace "jobs"))
                                                  ("Services" ,(ns-path namespace "services"))
                                                  ("Volumes" ,(ns-path namespace "persistentvolumeclaims")))
                            for items = (ignore-errors (jget (kube-request "GET" path :not-found nil) "items"))
                            when (and items (plusp (length items)))
                              collect (obj "kind" label
                                           "names" (map 'vector #'object-name items)))
                      'vector)
           "sessions" (coerce (project-session-names name) 'vector)))))
