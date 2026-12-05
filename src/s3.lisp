;;;; A bucket for each project in the cluster's S3 service, and keys for its
;;;; sessions (multigr8-kdw.12).
;;;;
;;;; The bucket is named as the project's namespace and made with the S3 service's
;;;; admin key, kept in the credentials Secret as s3-access-key and s3-secret-key and
;;;; never shown. A session's key is the service's STS AssumeRole with a policy for its
;;;; project's bucket alone: it reaches that bucket and nothing else, lists no other,
;;;; makes no bucket, and lasts at most 12 hours. The GUI writes it into the
;;;; running session through the cluster's API, to a file outside its home, and
;;;; again before it ends (multigr8-7p3); AWS's credential_process
;;;; (multigr8-s3-credentials) reads that file, so aws, the SDKs and rclone take the
;;;; new one themselves, and the session never connects to the GUI for it. The
;;;; operator chose a real, narrow key over gr8s re-signing requests (2026-12-04).

(in-package #:multigr8)

(defparameter +s3-region+ "us-east-1" "The region S3 requests are signed for; RustFS takes any.")

(defparameter +s3-key-renew-seconds+ 7200
  "How long before a session's key ends a new one is written: credential_process
is asked again minutes before the end.")

(defun s3-enabled-p () (and (config-s3-endpoint *config*) t))

(defun s3-admin-keys ()
  "The S3 service's admin key, (access . secret), from the credentials Secret: for
another cluster's, s3-admin-NAME as ACCESS:SECRET (multigr8-7g0)."
  (let ((tokens (read-credentials)))
    (if (home-bound-p)
        (let ((access (gethash "s3-access-key" tokens))
              (secret (gethash "s3-secret-key" tokens)))
          (unless (and (plusp (length (or access ""))) (plusp (length (or secret ""))))
            (error "no S3 admin key: set s3-access-key and s3-secret-key in the credentials Secret"))
          (cons access secret))
        (let* ((value (gethash (format nil "s3-admin-~A" (current-cluster-name)) tokens))
               (colon (and value (position #\: value))))
          (unless colon
            (error "no S3 key for cluster ~A: set s3-admin-~:*~A in the credentials Secret as ACCESS:SECRET"
                   (current-cluster-name)))
          (cons (subseq value 0 colon) (subseq value (1+ colon)))))))

(defun project-bucket (project)
  "PROJECT's bucket: its namespace's name, after the cluster's bucket prefix, which
makes it its own where bucket names are global; past 63, cut short with a digest."
  (let ((bucket (concatenate 'string (config-s3-bucket-prefix *config*) (project-namespace project))))
    (if (<= (length bucket) 63)
        bucket
        (format nil "~A-~A" (string-right-trim "-" (subseq bucket 0 54)) (subseq (hex (sha256 bucket)) 0 8)))))

(defun amz-date (&optional (time (get-universal-time)))
  (multiple-value-bind (s m h d mo y) (decode-universal-time time 0)
    (format nil "~4,'0D~2,'0D~2,'0DT~2,'0D~2,'0D~2,'0DZ" y mo d h m s)))

(defun sigv4-authorization (method url payload-hash date keys service &key (region +s3-region+))
  "The Authorization header of AWS Signature V4 for METHOD on URL, signing its host,
x-amz-content-sha256 (PAYLOAD-HASH) and x-amz-date (DATE) headers with KEYS, for
REGION."
  (multiple-value-bind (scheme host port path) (parse-url url)
    (declare (ignore scheme host port))
    (let* ((query (position #\? path))
           (canonical (format nil "~A~%~A~%~A~%host:~A~%x-amz-content-sha256:~A~%x-amz-date:~A~%~%~A~%~A"
                              method (subseq path 0 query) (if query (subseq path (1+ query)) "")
                              (host-header url) payload-hash date
                              "host;x-amz-content-sha256;x-amz-date" payload-hash))
           (day (subseq date 0 8))
           (scope (format nil "~A/~A/~A/aws4_request" day region service))
           (to-sign (format nil "AWS4-HMAC-SHA256~%~A~%~A~%~A" date scope (hex (sha256 canonical))))
           (key (reduce (lambda (key part) (hmac-sha256 key part))
                        (list day region service "aws4_request")
                        :initial-value (concatenate 'string "AWS4" (cdr keys)))))
      (format nil "AWS4-HMAC-SHA256 Credential=~A/~A, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=~A"
              (car keys) scope (hex (hmac-sha256 key to-sign))))))

(defun s3-request (method path &key body content-type (service "s3") (keys (s3-admin-keys))
                                    (endpoint (config-s3-endpoint *config*)))
  "Send one signed request to the S3 service, or to ENDPOINT; (values status body-string)."
  (let* ((url (concatenate 'string (string-right-trim "/" endpoint) path))
         (body (and body (octets body)))
         (hash (hex (sha256 (or body (make-array 0 :element-type '(unsigned-byte 8))))))
         (date (amz-date)))
    (multiple-value-bind (status headers response)
        (http-request method url :body body :timeout 15
                      :headers (append `(("x-amz-date" . ,date) ("x-amz-content-sha256" . ,hash)
                                         ("Authorization" . ,(sigv4-authorization method url hash date keys service
                                                                                  :region (config-s3-region *config*))))
                                       (and content-type `(("Content-Type" . ,content-type)))))
      (declare (ignore headers))
      (values status (from-utf8 response)))))

(defvar *s3-buckets-made* (make-hash-table :test 'equal :synchronized t)
  "Buckets this GUI made or found, by cluster and name, so a session's key doesn't
ask again.")

(defun ensure-project-bucket (project)
  "Make PROJECT's bucket unless it is there; its name."
  (let ((bucket (project-bucket project)))
    (unless (gethash (list (current-cluster-name) bucket) *s3-buckets-made*)
      (multiple-value-bind (status body)
          ;; Outside us-east-1, AWS wants the region the bucket is in.
          (s3-request "PUT" (format nil "/~A" bucket)
                      :body (and (not (equal (config-s3-region *config*) "us-east-1"))
                                 (format nil "<CreateBucketConfiguration><LocationConstraint>~A</LocationConstraint></CreateBucketConfiguration>"
                                         (config-s3-region *config*))))
        (unless (or (= status 200) (search "BucketAlreadyOwnedByYou" body))
          (error "S3 refused to make the bucket ~A (~D): ~A" bucket status (xml-text body "Message"))))
      (setf (gethash (list (current-cluster-name) bucket) *s3-buckets-made*) t)
      (log-info "project ~A: bucket ~A" project bucket))
    bucket))

(defun xml-text (xml element)
  "The text of XML's first ELEMENT, or NIL."
  (let* ((open (format nil "<~A>" element))
         (start (search open xml))
         (end (and start (search (format nil "</~A>" element) xml :start2 start))))
    (and end (subseq xml (+ start (length open)) end))))

(defun bucket-policy (bucket)
  (to-json (obj "Version" "2012-10-17"
                "Statement" (vector (obj "Effect" "Allow" "Action" (vector "s3:*")
                                         "Resource" (vector (format nil "arn:aws:s3:::~A" bucket)
                                                            (format nil "arn:aws:s3:::~A/*" bucket)))))))

(defun mint-bucket-key (bucket session)
  "A key for BUCKET alone, from the S3 service's STS, as credential_process wants it."
  (multiple-value-bind (status body)
      (s3-request "POST" "/" :service "sts" :content-type "application/x-www-form-urlencoded"
                  :endpoint (or (config-s3-sts-endpoint *config*) (config-s3-endpoint *config*))
                  :body (query-string `(("Action" . "AssumeRole") ("Version" . "2011-06-15")
                                        ("RoleArn" . ,(config-s3-role-arn *config*))
                                        ("RoleSessionName" . ,session)
                                        ("DurationSeconds" . ,(config-s3-key-seconds *config*))
                                        ("Policy" . ,(bucket-policy bucket)))))
    (let ((access (xml-text body "AccessKeyId")))
      (unless (and (= status 200) access)
        (error "S3 gave no key for ~A (~D): ~A" bucket status (or (xml-text body "Message") "")))
      (obj "Version" 1 "AccessKeyId" access
           "SecretAccessKey" (xml-text body "SecretAccessKey")
           "SessionToken" (xml-text body "SessionToken")
           "Expiration" (xml-text body "Expiration")))))

(defparameter +s3-key-file+ "/tmp/multigr8-s3-key.json"
  "Where a session's key is written: in the container, not on its volume.")

(defun session-s3-key (session)
  "A new key for session SESSION's project bucket."
  (let* ((claim (or (get-claim session) (error "no session ~A" session)))
         (project (session-project-name claim)))
    (unless (and project (plusp (length project))) (error "session ~A has no project, so no bucket" session))
    (mint-bucket-key (ensure-project-bucket project) session)))

(defvar *s3-delivered* (make-hash-table :test 'equal :synchronized t)
  "Each session's key as written, by name: (pod-uid . due), DUE the universal time
to write a new one.")

(defun pod-env-value (pod name)
  (let ((variable (find name (jget pod "spec" "containers" 0 "env")
                        :key (lambda (v) (jget v "name")) :test #'equal)))
    (and variable (jget variable "value"))))

(defun deliver-s3-key (name)
  "Mint session NAME's key and write it into its Pod; when to write the next."
  (with-session-cluster (name)
    (let* ((key (session-s3-key name))
           (expires (parse-iso-time (jget key "Expiration"))))
      (multiple-value-bind (output failure)
          (exec-run (sessions-namespace) name "agent"
                    (list "sh" "-c" "umask 077 && cat > \"$1.new\" && mv -f \"$1.new\" \"$1\"" "s3" +s3-key-file+)
                    :input (utf8 (to-json key)) :max 4096)
        (when failure (error "writing its key: ~A ~A" failure output)))
      ;; Short keys, as a role may allow only an hour, are renewed halfway.
    (- (or expires (+ (get-universal-time) (config-s3-key-seconds *config*)))
       (min +s3-key-renew-seconds+ (floor (config-s3-key-seconds *config*) 2))))))

(defun deliver-s3-keys ()
  "Write a key into each running session with a bucket that has none, a new Pod, or
one ending within +S3-KEY-RENEW-SECONDS+ (from housekeeping). Nothing is asked of a session
otherwise, so this is one exec per session every ten hours or so."
  (let ((running '())
        (now (get-universal-time)))
    (dolist (record (with-state (alexandria:hash-table-values *sessions*)))
      (let* ((pod (session-pod record))
             (name (session-name record))
             (uid (jget pod "metadata" "uid")))
        (when (and (session-claim record) uid
                   (equal "Running" (jget pod "status" "phase"))
                   (pod-env-value pod "MULTIGR8_BUCKET"))
          (push name running)
          (let ((delivered (gethash name *s3-delivered*)))
            (when (or (not (equal uid (car delivered))) (>= now (cdr delivered)))
              (setf (gethash name *s3-delivered*)
                    (cons uid (handler-case (deliver-s3-key name)
                                (error (e)
                                  (log-warn "session ~A: its S3 key: ~A" name e)
                                  (+ now 60))))))))))
    ;; A session gone has no key to renew; the one it had ends by itself.
    (loop for name in (alexandria:hash-table-keys *s3-delivered*)
          unless (member name running :test #'equal)
            do (remhash name *s3-delivered*))))

(defun s3-session-host ()
  "The host sessions reach the S3 service at, when it is on."
  (and (s3-enabled-p) (nth-value 1 (parse-url (config-s3-session-endpoint *config*)))))
