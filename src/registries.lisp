;;;; Pulling images on other clusters (multigr8-fa1).
;;;;
;;;; A cluster's sessions may pull from its cloud provider's registry. A cluster
;;;; entry names the Secrets its Pods pull with (imagePullSecrets), which the
;;;; operator keeps; or, for Amazon ECR, whose pull tokens last 12 hours, the Secret
;;;; the GUI keeps itself: every six hours it asks ECR for a token with the AWS key
;;;; ecr-CLUSTER in the credentials Secret (ACCESS_KEY_ID:SECRET_ACCESS_KEY, an IAM
;;;; user that may only GetAuthorizationToken and pull), and writes it there. The
;;;; key never leaves the GUI; the cluster holds only the token. A refresh that
;;;; fails is tried again within a minute and shows on the cluster.

(in-package #:multigr8)

(defparameter +ecr-refresh-seconds+ (* 6 3600)
  "How long before an ECR token ends a new one is asked for: it lasts 12 hours.")

(defvar *pull-secrets* (make-hash-table :test 'equal :synchronized t)
  "Each cluster's ECR pull Secret: (due . failure), by cluster name; DUE the universal
time to refresh it, FAILURE why the last refresh failed, or NIL.")

(defun ecr-keys (cluster-name)
  "The AWS key for CLUSTER-NAME's ECR, (access . secret), from the credentials Secret."
  (let* ((value (gethash (format nil "ecr-~A" cluster-name) (read-credentials)))
         (colon (and value (position #\: value))))
    (unless colon
      (error "no AWS key for its ECR: set ecr-~A in the credentials Secret as ACCESS_KEY_ID:SECRET_ACCESS_KEY"
             cluster-name))
    (cons (subseq value 0 colon) (subseq value (1+ colon)))))

(defun ecr-authorization (ecr keys)
  "ECR's answer to GetAuthorizationToken for ECR's region, as KEYS:
(values registry-host token expires), TOKEN the Base64 of AWS:PASSWORD."
  (let* ((region (getf ecr :region))
         (url (or (getf ecr :endpoint) (format nil "https://api.ecr.~A.amazonaws.com/" region)))
         (body (utf8 "{}"))
         (hash (hex (sha256 body)))
         (date (amz-date)))
    (multiple-value-bind (status headers response)
        (http-request "POST" url :body body :timeout 15
                      :headers `(("Content-Type" . "application/x-amz-json-1.1")
                                 ("X-Amz-Target" . "AmazonEC2ContainerRegistry_V20150921.GetAuthorizationToken")
                                 ("x-amz-date" . ,date) ("x-amz-content-sha256" . ,hash)
                                 ("Authorization" . ,(sigv4-authorization "POST" url hash date keys "ecr"
                                                                          :region region))))
      (declare (ignore headers))
      (let* ((answer (ignore-errors (parse-json (from-utf8 response))))
             (data (and (hash-table-p answer) (jget answer "authorizationData" 0))))
        (unless (and (= status 200) data (stringp (jget data "authorizationToken")))
          (error "ECR gave no token (~D): ~A" status
                 (or (and (hash-table-p answer) (jget answer "message")) "")))
        (values (nth-value 1 (parse-url (jget data "proxyEndpoint")))
                (jget data "authorizationToken")
                (let ((at (jget data "expiresAt")))
                  (if (realp at)
                      (+ (floor at) (encode-universal-time 0 0 0 1 1 1970 0))
                      (+ (get-universal-time) 43200))))))))

(defun pull-secret-object (name registry token)
  (obj "apiVersion" "v1" "kind" "Secret" "type" "kubernetes.io/dockerconfigjson"
       "metadata" (obj "name" name "labels" (obj +label-managed+ "multigr8"))
       "data" (obj ".dockerconfigjson"
                   (base64-encode (to-json (obj "auths" (obj registry (obj "auth" token))))))))

(defun refresh-ecr-secret ()
  "Write the cluster bound now's ECR pull Secret afresh; when to refresh it next."
  (let* ((ecr (config-ecr *config*))
         (name (getf ecr :secret))
         (path (ns-path (sessions-namespace) "secrets" name)))
    (multiple-value-bind (registry token expires) (ecr-authorization ecr (ecr-keys (current-cluster-name)))
      (let ((object (pull-secret-object name registry token)))
        (if (kube-request "GET" path :not-found nil)
            (kube-merge-patch path (obj "data" (jget object "data")))
            (kube-request "POST" (ns-path (sessions-namespace) "secrets") :body object)))
      (log-info "cluster ~A: ECR pull Secret ~A refreshed for ~A" (current-cluster-name) name registry)
      (max (+ (get-universal-time) 60) (- expires +ecr-refresh-seconds+)))))

(defun refresh-pull-secrets ()
  "Refresh each cluster's ECR pull Secret that is due (from housekeeping)."
  (let ((now (get-universal-time)))
    (dolist (cluster *clusters*)
      (with-cluster (cluster)
        (when (config-ecr *config*)
          (let ((state (gethash (current-cluster-name) *pull-secrets*)))
            (when (or (null state) (>= now (car state)))
              (setf (gethash (current-cluster-name) *pull-secrets*)
                    (handler-case (cons (refresh-ecr-secret) nil)
                      (error (e)
                        (log-warn "cluster ~A: ECR pull Secret: ~A" (current-cluster-name) e)
                        (cons (+ now 60) (truncate-string (princ-to-string e) 200))))))))))))

(defun pull-failure (cluster)
  "Why CLUSTER's pull Secret couldn't be refreshed last, or NIL."
  (cdr (gethash (cluster-name cluster) *pull-secrets*)))
