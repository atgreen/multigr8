;;;; Configuration and the command line.

(in-package #:multigr8)

(defparameter +version+ "0.1.0")

(defun env-file-or-value (name)
  "Environment variable NAME, or the contents of the file NAME_FILE names."
  (or (env name)
      (when-let (file (env (concatenate 'string name "_FILE")))
        (string-trim '(#\Newline #\Space #\Return) (read-file-into-string file)))))

(defun load-secret (data-directory)
  "The key hook tokens and cookies are made with. It must outlive the process,
since running session Pods hold tokens made from it."
  (or (when-let (value (env-file-or-value "MULTIGR8_SECRET")) (utf8 value))
      (when data-directory
        (let ((file (merge-pathnames "secret" (uiop:ensure-directory-pathname data-directory))))
          (ensure-directories-exist file)
          (unless (probe-file file)
            (with-open-file (out file :direction :output :element-type '(unsigned-byte 8))
              (sb-posix:chmod (namestring file) #o600)
              (write-sequence (utf8 (hex (random-bytes 32))) out)))
          (read-file-into-byte-vector file)))
      (progn (log-warn "no MULTIGR8_SECRET or data directory: session tokens end with this process")
             (random-bytes 32))))

(defun loopback-p (address)
  (member address '("127.0.0.1" "::1" "localhost") :test #'string=))

(defun configure ()
  "Build *CONFIG* from the environment."
  (let* ((data (env "MULTIGR8_DATA"))
         (address (env "MULTIGR8_ADDRESS" "0.0.0.0"))
         (egress (env "MULTIGR8_EGRESS" "gr8s")))
    (unless (member egress '("gr8s" "none") :test #'string=)
      (error "MULTIGR8_EGRESS must be gr8s or none, not ~S" egress))
    (setf *config*
          (make-config
           :namespace (env "MULTIGR8_NAMESPACE"
                           (if (in-cluster-kube) "multigr8-agents" (kube-namespace *kube*)))
           :image (env "MULTIGR8_IMAGE" (config-image (make-config)))
           :toolkit (env "MULTIGR8_TOOLKIT")
           :toolkit-image (env "MULTIGR8_TOOLKIT_IMAGE" (config-toolkit-image (make-config)))
           :gr8-image (env "MULTIGR8_GR8_IMAGE")
           :gr8-mount (let ((mount (env "MULTIGR8_GR8_MOUNT" "copy")))
                        (cond ((string= mount "copy") :copy)
                              ((string= mount "image") :image)
                              (t (error "MULTIGR8_GR8_MOUNT must be copy or image, not ~S" mount))))
           :project-prefix (let ((prefix (env "MULTIGR8_PROJECT_PREFIX" "mg8-")))
                             (unless (and (<= 1 (length prefix) 20) (alpha-char-p (char prefix 0))
                                          (every (lambda (c) (or (char<= #\a c #\z) (digit-char-p c) (char= c #\-))) prefix))
                               (error "MULTIGR8_PROJECT_PREFIX must be at most 20 lowercase letters, digits and dashes, starting with a letter, not ~S" prefix))
                             prefix)
           :build-registry (env "MULTIGR8_BUILD_REGISTRY")
           :s3-endpoint (env "MULTIGR8_S3_ENDPOINT")
           :s3-session-endpoint (env "MULTIGR8_S3_SESSION_ENDPOINT" (config-s3-session-endpoint (make-config)))
           :builder-image (env "MULTIGR8_BUILDER_IMAGE" (config-builder-image (make-config)))
           :storage (env "MULTIGR8_STORAGE" "10Gi")
           :storage-class (env "MULTIGR8_STORAGE_CLASS")
           :cpu-request (env "MULTIGR8_CPU_REQUEST" "500m")
           :memory-request (env "MULTIGR8_MEMORY_REQUEST" "1Gi")
           :cpu-limit (env "MULTIGR8_CPU_LIMIT" "2")
           :memory-limit (env "MULTIGR8_MEMORY_LIMIT" "4Gi")
           :hook-url (env "MULTIGR8_HOOK_URL")
           :secret (load-secret data)
           :egress (if (string= egress "gr8s") :gr8s :none)
           :git-name (env "MULTIGR8_GIT_NAME" "multigr8 agent")
           :git-email (env "MULTIGR8_GIT_EMAIL" "agent@multigr8.invalid")
           :data-directory data
           :port (parse-integer (env "MULTIGR8_PORT" "8080"))
           :hook-port (let ((port (env "MULTIGR8_HOOK_PORT"))) (and port (parse-integer port)))
           :address address
           :hook-address (env "MULTIGR8_HOOK_ADDRESS")
           :password-hash (env-file-or-value "MULTIGR8_PASSWORD_HASH")
           :origin (env "MULTIGR8_ORIGIN")
           :notify-url (env "MULTIGR8_NOTIFY_URL")
           :public-url (env "MULTIGR8_PUBLIC_URL")
           :max-running (let ((n (env "MULTIGR8_MAX_RUNNING"))) (and n (parse-integer n)))
           :sizes (let ((sizes (env "MULTIGR8_SIZES"))) (and sizes (parse-sizes sizes)))))
    (setf *credentials-source*
          (let ((source (env "MULTIGR8_CREDENTIALS")))
            (if source
                (let ((slash (position #\/ source)))
                  (if slash
                      (cons (subseq source 0 slash) (subseq source (1+ slash)))
                      (cons (kube-namespace *kube*) source)))
                ;; Unset (a development GUI): beside the sessions, so the Credentials
                ;; page works with nothing to set up (multigr8-k2a).
                (cons (config-namespace *config*) "multigr8-credentials"))))
    (setf *allow-no-login* (and (env "MULTIGR8_NO_LOGIN") t))
    (setf *push-insecure* (and (env "MULTIGR8_PUSH_INSECURE") t))
    (setf *alert-hook-refusals* (parse-integer (env "MULTIGR8_ALERT_HOOK_REFUSALS" "30")))
    (setf *discard-seconds* (* 3600 (parse-integer (env "MULTIGR8_DISCARD_HOURS" "24"))))
    (setf *usage-ceiling* (parse-integer (env "MULTIGR8_USAGE_CEILING" "90")))
    (setf *resource-recheck-seconds* (parse-integer (env "MULTIGR8_RECHECK_SECONDS" "60")))
    ;; MULTIGR8_STUCK_SECONDS is for tests; people set minutes.
    (setf *stuck-seconds* (cond ((env "MULTIGR8_STUCK_SECONDS") (parse-integer (env "MULTIGR8_STUCK_SECONDS")))
                                ((env "MULTIGR8_STUCK_MINUTES") (* 60 (parse-integer (env "MULTIGR8_STUCK_MINUTES"))))
                                (t 600)))
    (when (and *allow-no-login* (not (loopback-p address)))
      (error "MULTIGR8_NO_LOGIN serves terminals to anyone who connects: only with MULTIGR8_ADDRESS=127.0.0.1"))
    (unless (or *allow-no-login* (config-password-hash *config*))
      (error "set MULTIGR8_PASSWORD_HASH (from `multigr8 hash-password`)"))
    (setf *static-directory*
          (uiop:ensure-directory-pathname
           (or (env "MULTIGR8_STATIC")
               (namestring (asdf:system-relative-pathname "multigr8" "static/")))))
    *config*))

(defun start ()
  (setf *kube* (load-kube))
  (configure)
  (setf *clusters* (load-clusters))
  (dolist (cluster (rest *clusters*))
    (log-info "cluster ~A: sessions in ~A on ~A~@[, projects ~{~A~^, ~}~]" (cluster-name cluster)
              (config-namespace (cluster-config cluster)) (kube-server (cluster-kube cluster))
              (cluster-projects cluster)))
  (log-info "multigr8 ~A: sessions in ~A on ~A, egress ~(~A~)~@[, dev toolkit ~A~]"
            +version+ (sessions-namespace) (kube-server *kube*) (config-egress *config*)
            (config-toolkit *config*))
  (start-watches)
  (when (config-hook-port *config*)
    (start-listener (or (config-hook-address *config*) (config-address *config*)) (config-hook-port *config*)
                    :hooks-only t))
  (start-listener (config-address *config*) (config-port *config*)))

(defun stop ()
  (stop-watches)
  (stop-listener))

(defun main ()
  (let ((arguments (uiop:command-line-arguments)))
    (handler-case
        (cond ((equal (first arguments) "hash-password")
               (format *error-output* "Password: ") (force-output *error-output*)
               (let ((password (read-line)))
                 (format t "~A~%" (hash-password password))))
              ((member (first arguments) '("version" "--version") :test #'equal)
               (format t "multigr8 ~A~%" +version+))
              ((or (null arguments) (equal (first arguments) "serve"))
               (start)
               (loop (sleep 3600)))
              (t (format *error-output* "usage: multigr8 [serve | hash-password | version]~%")
                 (uiop:quit 2)))
      (sb-sys:interactive-interrupt ()
        (stop)
        (uiop:quit 130))
      (error (e)
        (format *error-output* "multigr8: ~A~%" e)
        (uiop:quit 1)))))
