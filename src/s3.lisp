;;;; A bucket for each project in the cluster's S3 service, and keys for its
;;;; sessions (multigr8-kdw.12).
;;;;
;;;; The bucket is named as the project's namespace and made with the S3 service's
;;;; admin key, kept in the credentials Secret as s3-access-key and s3-secret-key and
;;;; never shown. A session's key is the service's STS AssumeRole with a policy for its
;;;; project's bucket alone: it reaches that bucket and nothing else, lists no other,
;;;; makes no bucket, and lasts at most 12 hours. The session asks for one through
;;;; its hook token as AWS's credential_process (multigr8-s3-credentials), so aws, the
;;;; SDKs and rclone renew it themselves and no key is kept in the session. The
;;;; operator chose a real, narrow key over gr8s re-signing requests (2026-12-04).

(in-package #:multigr8)

(defparameter +s3-region+ "us-east-1" "The region S3 requests are signed for; RustFS takes any.")

(defparameter +s3-key-seconds+ 43200
  "How long a session's key is asked to last: RustFS gives at most 12 hours.")

(defparameter +s3-key-renew-seconds+ 3600
  "A cached key with less than this left is replaced rather than handed out.")

(defun s3-enabled-p () (and (config-s3-endpoint *config*) t))

(defun s3-admin-keys ()
  "The S3 service's admin key, (access . secret), from the credentials Secret."
  (let* ((tokens (read-credentials))
         (access (gethash "s3-access-key" tokens))
         (secret (gethash "s3-secret-key" tokens)))
    (unless (and (plusp (length (or access ""))) (plusp (length (or secret ""))))
      (error "no S3 admin key: set s3-access-key and s3-secret-key in the credentials Secret"))
    (cons access secret)))

(defun project-bucket (project) (project-namespace project))

(defun amz-date (&optional (time (get-universal-time)))
  (multiple-value-bind (s m h d mo y) (decode-universal-time time 0)
    (format nil "~4,'0D~2,'0D~2,'0DT~2,'0D~2,'0D~2,'0DZ" y mo d h m s)))

(defun sigv4-authorization (method url payload-hash date keys service)
  "The Authorization header of AWS Signature V4 for METHOD on URL, signing its host,
x-amz-content-sha256 (PAYLOAD-HASH) and x-amz-date (DATE) headers with KEYS."
  (multiple-value-bind (scheme host port path) (parse-url url)
    (declare (ignore scheme host port))
    (let* ((query (position #\? path))
           (canonical (format nil "~A~%~A~%~A~%host:~A~%x-amz-content-sha256:~A~%x-amz-date:~A~%~%~A~%~A"
                              method (subseq path 0 query) (if query (subseq path (1+ query)) "")
                              (host-header url) payload-hash date
                              "host;x-amz-content-sha256;x-amz-date" payload-hash))
           (day (subseq date 0 8))
           (scope (format nil "~A/~A/~A/aws4_request" day +s3-region+ service))
           (to-sign (format nil "AWS4-HMAC-SHA256~%~A~%~A~%~A" date scope (hex (sha256 canonical))))
           (key (reduce (lambda (key part) (hmac-sha256 key part))
                        (list day +s3-region+ service "aws4_request")
                        :initial-value (concatenate 'string "AWS4" (cdr keys)))))
      (format nil "AWS4-HMAC-SHA256 Credential=~A/~A, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=~A"
              (car keys) scope (hex (hmac-sha256 key to-sign))))))

(defun s3-request (method path &key body content-type (service "s3") (keys (s3-admin-keys)))
  "Send one signed request to the S3 service; (values status body-string)."
  (let* ((url (concatenate 'string (string-right-trim "/" (config-s3-endpoint *config*)) path))
         (body (and body (octets body)))
         (hash (hex (sha256 (or body (make-array 0 :element-type '(unsigned-byte 8))))))
         (date (amz-date)))
    (multiple-value-bind (status headers response)
        (http-request method url :body body :timeout 15
                      :headers (append `(("x-amz-date" . ,date) ("x-amz-content-sha256" . ,hash)
                                         ("Authorization" . ,(sigv4-authorization method url hash date keys service)))
                                       (and content-type `(("Content-Type" . ,content-type)))))
      (declare (ignore headers))
      (values status (from-utf8 response)))))

(defvar *s3-buckets-made* (make-hash-table :test 'equal :synchronized t)
  "Buckets this GUI made or found, so a session's key doesn't ask again.")

(defun ensure-project-bucket (project)
  "Make PROJECT's bucket unless it is there; its name."
  (let ((bucket (project-bucket project)))
    (unless (gethash bucket *s3-buckets-made*)
      (multiple-value-bind (status body) (s3-request "PUT" (format nil "/~A" bucket))
        (unless (or (= status 200) (search "BucketAlreadyOwnedByYou" body))
          (error "S3 refused to make the bucket ~A (~D): ~A" bucket status (xml-text body "Message"))))
      (setf (gethash bucket *s3-buckets-made*) t)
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
                  :body (query-string `(("Action" . "AssumeRole") ("Version" . "2011-06-15")
                                        ("RoleArn" . "arn:aws:iam::multigr8:role/session")
                                        ("RoleSessionName" . ,session)
                                        ("DurationSeconds" . ,+s3-key-seconds+)
                                        ("Policy" . ,(bucket-policy bucket)))))
    (let ((access (xml-text body "AccessKeyId")))
      (unless (and (= status 200) access)
        (error "S3 gave no key for ~A (~D): ~A" bucket status (or (xml-text body "Message") "")))
      (obj "Version" 1 "AccessKeyId" access
           "SecretAccessKey" (xml-text body "SecretAccessKey")
           "SessionToken" (xml-text body "SessionToken")
           "Expiration" (xml-text body "Expiration")))))

(defvar *s3-keys* (make-hash-table :test 'equal :synchronized t)
  "Each bucket's key, as last minted, by bucket: a project's sessions share it.")

(defun session-s3-key (session)
  "A key for session SESSION's project bucket, minted or cached."
  (let* ((claim (or (get-claim session) (bad-request "no session ~A" session)))
         (project (session-project-name claim)))
    (unless (and project (plusp (length project))) (bad-request "session ~A has no project, so no bucket" session))
    (let* ((bucket (ensure-project-bucket project))
           (cached (gethash bucket *s3-keys*))
           (expires (and cached (parse-iso-time (jget cached "Expiration")))))
      (if (and expires (> (- expires (get-universal-time)) +s3-key-renew-seconds+))
          cached
          (setf (gethash bucket *s3-keys*) (mint-bucket-key bucket session))))))

(defun s3-session-host ()
  "The host sessions reach the S3 service at, when it is on."
  (and (s3-enabled-p) (nth-value 1 (parse-url (config-s3-session-endpoint *config*)))))
