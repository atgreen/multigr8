;;;; Clusters (multigr8-j31): sessions on more than one cluster, from one GUI.
;;;;
;;;; The GUI's own cluster holds its state: missions, projects, templates, lessons,
;;;; logins, passkeys, web push, credentials and the global hosts. MULTIGR8_CLUSTERS
;;;; names a JSON file of further clusters, each a kubeconfig, the namespace its
;;;; sessions live in, and whatever of the session settings differ there. The GUI
;;;; only connects out to them, through their API: their sessions report through
;;;; their event files, get their S3 keys and builds written in, and nothing there
;;;; connects back.
;;;;
;;;; Everything done for one session is done on its cluster: *KUBE* and *CONFIG* are
;;;; bound to that cluster's around it. Whatever a cluster says is untrusted: a
;;;; session belongs to the cluster that first reported it, and a second cluster
;;;; naming it too is ignored, so one can't shadow another's sessions.

(in-package #:multigr8)

(defun home-bound-p ()
  "True when requests go to the GUI's own cluster now."
  (or (null *cluster*) (eq *cluster* (home-cluster))))

(defun project-cluster (project)
  "The cluster PROJECT's sessions start on: the one listing it, else the GUI's own."
  (or (and (plusp (length (or project "")))
           (find-if (lambda (cluster) (member project (cluster-projects cluster) :test #'equal))
                    (rest *clusters*)))
      (home-cluster)))

(defun watch-key (path)
  "PATH as the health page lists it: with its cluster's name, unless it is the GUI's own."
  (if (and *cluster* (not (eq *cluster* (home-cluster))))
      (format nil "~A:~A" (cluster-name *cluster*) path)
      path))

(defun find-cluster (name)
  (find name *clusters* :key #'cluster-name :test #'equal))

(defun current-cluster-name ()
  (let ((cluster (or *cluster* (home-cluster))))
    (and cluster (cluster-name cluster))))

(defun cluster-of (name)
  "The cluster session NAME is on; for a name it doesn't know (a build's, one being
made), the one bound now, else the GUI's own."
  (let ((cluster (with-state (let ((record (gethash name *sessions*)))
                               (and record (session-cluster record))))))
    (or (and cluster (find-cluster cluster)) *cluster* (home-cluster))))

(defun session-here-p (record)
  "True when RECORD is a session of the cluster bound now, or of none yet."
  (let ((cluster (session-cluster record)))
    (or (null cluster) (equal cluster (current-cluster-name)))))

(defun claim-for-cluster-p (name)
  "True when a claim NAME the cluster bound now reports may be taken as its session:
no session of that name is on another cluster, unless this is the GUI's own, whose
claims no other cluster can take."
  (with-state (let ((record (gethash name *sessions*)))
                (or (null record) (null (session-claim record)) (session-here-p record)
                    (eq (or *cluster* (home-cluster)) (home-cluster))))))

(defun cluster-thread (name function)
  "A thread called NAME running FUNCTION on the cluster bound now."
  (let ((cluster *cluster*))
    (bt:make-thread (lambda () (with-cluster (cluster) (funcall function))) :name name)))

(defun failure-text (failure)
  "FAILURE, a condition, as a person reads it."
  (typecase failure
    (usocket:timeout-error "it timed out")
    (usocket:connection-refused-error "it refused the connection")
    (usocket:host-unreachable-error "its host is unreachable")
    (usocket:ns-host-not-found-error "its name isn't found")
    (kube-error (format nil "its API said ~A: ~A" (kube-error-status failure) (kube-error-message failure)))
    (t (princ-to-string failure))))

(defun note-cluster-failure (failure)
  "The cluster bound now failed with FAILURE, or answered again when it is NIL."
  (let ((cluster *cluster*))
    (when cluster
      (let ((text (and failure (truncate-string (failure-text failure) 200))))
        (unless (equal text (cluster-failure cluster))
          (setf (cluster-failure cluster) text)
          (if text
              (log-warn "cluster ~A can't be reached: ~A" (cluster-name cluster) text)
              (log-info "cluster ~A answers" (cluster-name cluster)))
          ;; Its sessions' states changed with it.
          (dolist (record (with-state (loop for r being the hash-values of *sessions*
                                            when (equal (session-cluster r) (cluster-name cluster))
                                              collect r)))
            (changed record)))))))

(defun record-cluster-failure (record)
  "Why RECORD's cluster can't be reached, or NIL."
  (let ((cluster (and (session-cluster record) (find-cluster (session-cluster record)))))
    (and cluster (cluster-failure cluster))))

;;; The list

(defun cluster-name-p (name)
  (and (stringp name) (<= 1 (length name) 20)
       (alpha-char-p (char name 0))
       (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (char= c #\-))) name)))

(defun cluster-object-name-p (name)
  "NAME as a Kubernetes object may be named: a DNS subdomain."
  (and (< 0 (length name) 254)
       (alphanumericp (char name 0)) (alphanumericp (char name (1- (length name))))
       (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (find c "-."))) name)))

(defparameter +cluster-settings+
  '(("namespace" . namespace) ("image" . image) ("toolkit" . toolkit)
    ("toolkitImage" . toolkit-image) ("gr8Image" . gr8-image) ("gr8Mount" . gr8-mount)
    ("egress" . egress) ("buildRegistry" . build-registry) ("s3Endpoint" . s3-endpoint)
    ("s3SessionEndpoint" . s3-session-endpoint) ("s3StsEndpoint" . s3-sts-endpoint)
    ("s3Region" . s3-region) ("s3RoleArn" . s3-role-arn) ("s3BucketPrefix" . s3-bucket-prefix)
    ("builderImage" . builder-image)
    ("storage" . storage) ("storageClass" . storage-class)
    ("cpuRequest" . cpu-request) ("memoryRequest" . memory-request)
    ("cpuLimit" . cpu-limit) ("memoryLimit" . memory-limit))
  "What a cluster's entry may set, by key, to the CONFIG slot it sets.")

(defun entry-config (home entry)
  "HOME's config as cluster ENTRY changes it. Its sessions have no hook URL: nothing
there connects to the GUI."
  (let ((config (copy-config home)))
    ;; Nothing there connects back: no hook URL, and neither the GUI's own cluster's
    ;; S3 service nor its registry unless the entry names them (multigr8-7g0).
    (setf (config-hook-url config) nil
          (config-s3-endpoint config) nil
          (config-build-registry config) nil)
    (let ((seconds (jget entry "s3KeySeconds")))
      (when seconds
        (unless (and (integerp seconds) (<= 900 seconds 43200))
          (error "s3KeySeconds is how long a session's S3 key lasts, 900 to 43200"))
        (setf (config-s3-key-seconds config) seconds)))
    (let ((prefix (jget entry "s3BucketPrefix")))
      (when (and prefix (not (and (stringp prefix) (<= (length prefix) 20)
                                  (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (char= c #\-))) prefix))))
        (error "s3BucketPrefix is at most 20 lowercase letters, digits and dashes")))
    ;; How its Pods pull images (multigr8-fa1).
    (let ((secrets (jget entry "imagePullSecrets")))
      (when secrets
        (unless (and (vectorp secrets) (every (lambda (s) (and (stringp s) (cluster-object-name-p s))) secrets))
          (error "imagePullSecrets is a list of Secret names"))
        (setf (config-image-pull-secrets config) (coerce secrets 'list))))
    (let ((ecr (jget entry "ecr")))
      (when ecr
        (unless (hash-table-p ecr) (error "ecr is an object: secret, region, and optionally endpoint"))
        (loop for key being the hash-keys of ecr
              unless (member key '("secret" "region" "endpoint") :test #'string=)
                do (error "unknown ecr setting ~S" key))
        (let ((secret (jget ecr "secret")) (region (jget ecr "region")) (endpoint (jget ecr "endpoint")))
          (unless (and (stringp secret) (cluster-object-name-p secret))
            (error "ecr's secret is the name of the pull Secret to keep"))
          (unless (and (stringp region) (plusp (length region))
                       (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (char= c #\-))) region))
            (error "ecr's region is an AWS region, us-east-1 say"))
          (unless (or (null endpoint) (and (stringp endpoint) (starts-with-p "http" endpoint)))
            (error "ecr's endpoint is a URL"))
          (setf (config-ecr config) (list :secret secret :region region :endpoint endpoint)))))
    (maphash (lambda (key value)
               (let ((slot (cdr (assoc key +cluster-settings+ :test #'string=))))
                 (when slot
                   (unless (and (stringp value) (plusp (length value)))
                     (error "cluster setting ~A must be a non-empty string" key))
                   (setf (slot-value config slot)
                         (cond ((string= key "egress")
                                (cond ((string= value "gr8s") :gr8s)
                                      ((string= value "none") :none)
                                      (t (error "egress must be gr8s or none, not ~S" value))))
                               ((string= key "gr8Mount")
                                (cond ((string= value "copy") :copy)
                                      ((string= value "image") :image)
                                      (t (error "gr8Mount must be copy or image, not ~S" value))))
                               (t value))))))
             entry)
    config))

(defun parse-clusters (text home &key (kube-of #'kubeconfig-kube))
  "The clusters TEXT, a JSON list, names beside HOME's config: CLUSTER structures,
each with its kube from KUBE-OF given its kubeconfig's path. Anything unknown or
malformed is an error, so a mistake stops the GUI rather than a cluster going
missing."
  (let ((entries (parse-json text))
        (names '()))
    (unless (vectorp entries) (error "the clusters file is a JSON list"))
    (loop for entry across entries
          collect (progn
                    (unless (hash-table-p entry) (error "each cluster is a JSON object"))
                    (loop for key being the hash-keys of entry
                          unless (or (member key '("name" "kubeconfig" "projects" "imagePullSecrets" "ecr"
                                                   "s3KeySeconds")
                                             :test #'string=)
                                     (assoc key +cluster-settings+ :test #'string=))
                            do (error "unknown cluster setting ~S" key))
                    (let ((name (jget entry "name"))
                          (kubeconfig (jget entry "kubeconfig"))
                          (projects (coerce (or (jget entry "projects") #()) 'list)))
                      (unless (cluster-name-p name)
                        (error "a cluster's name is at most 20 lowercase letters, digits and dashes, not ~S" name))
                      (when (member name names :test #'string=) (error "two clusters are named ~A" name))
                      (push name names)
                      (unless (and (stringp kubeconfig) (plusp (length kubeconfig)))
                        (error "cluster ~A needs a kubeconfig" name))
                      (unless (and (stringp (jget entry "namespace")) (plusp (length (jget entry "namespace"))))
                        (error "cluster ~A needs the namespace its sessions live in" name))
                      (unless (every #'stringp projects) (error "cluster ~A's projects are names" name))
                      (make-cluster :name name :kube (funcall kube-of kubeconfig)
                                    :config (entry-config home entry) :projects projects))))))

(defun load-clusters ()
  "The GUI's own cluster, then those MULTIGR8_CLUSTERS lists."
  (let* ((home (make-cluster :name (env "MULTIGR8_CLUSTER_NAME" "home") :kube *kube* :config *config*))
         (file (env "MULTIGR8_CLUSTERS"))
         (others (and file (parse-clusters (read-file-into-string file) *config*))))
    (unless (cluster-name-p (cluster-name home))
      (error "MULTIGR8_CLUSTER_NAME is at most 20 lowercase letters, digits and dashes"))
    (when (find (cluster-name home) others :key #'cluster-name :test #'string=)
      (error "a cluster is named ~A, as the GUI's own" (cluster-name home)))
    (cons home others)))

(defun clusters-json ()
  (coerce (loop for cluster in *clusters*
                collect (obj "name" (cluster-name cluster)
                             "home" (eq cluster (home-cluster))
                             "failure" (or (cluster-failure cluster) :null)
                             ;; Its pull Secret's last refresh, when it failed (multigr8-fa1).
                             "pullFailure" (or (pull-failure cluster) :null)))
          'vector))
