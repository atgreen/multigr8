;;;; A small Kubernetes API client: requests, watches and server-side apply.

(in-package #:multigr8)

(define-condition kube-error (error)
  ((status :initarg :status :reader kube-error-status)
   (reason :initarg :reason :initform nil :reader kube-error-reason)
   (message :initarg :message :reader kube-error-message))
  (:report (lambda (c s)
             (format s "Kubernetes API ~A: ~A" (kube-error-status c) (kube-error-message c)))))

(defstruct kube
  "Where the API server is and how to authenticate to it."
  server namespace tls token token-file)

(defvar *kube* nil "The cluster the GUI works on: its own, or the one *CLUSTER* names.")

(defvar *clusters* '()
  "Every cluster sessions run on, CLUSTER structures (clusters.lisp), the GUI's own
first (multigr8-j31).")

(defvar *cluster* nil
  "The cluster requests go to now, bound around what is done for one; NIL, the
GUI's own.")

(defparameter +service-account-directory+ "/var/run/secrets/kubernetes.io/serviceaccount/")

(defun in-cluster-kube ()
  "The Pod's own service account, when it runs in a cluster."
  (let ((dir +service-account-directory+))
    (when (probe-file (merge-pathnames "token" dir))
      (make-kube :server (format nil "https://~A" (env "MULTIGR8_API_HOST" "kubernetes.default.svc"))
                 :namespace (string-trim '(#\Newline #\Space)
                                         (read-file-into-string (merge-pathnames "namespace" dir)))
                 :tls (make-tls :ca-file (namestring (merge-pathnames "ca.crt" dir)))
                 :token-file (namestring (merge-pathnames "token" dir))))))

(defun write-private-file (octets)
  "OCTETS in a new file only this process's user can read; its name."
  (let ((path (format nil "~A/multigr8-~A" (env "TMPDIR" "/tmp") (hex (random-bytes 8)))))
    (with-open-file (out path :direction :output :element-type '(unsigned-byte 8)
                              :if-exists :supersede)
      (sb-posix:chmod path #o600)
      (write-sequence octets out))
    path))

(defun kubeconfig-kube (&optional file)
  "The current context of the user's kubeconfig, or of the kubeconfig FILE, as
kubectl resolves it."
  (let* ((text (uiop:run-program (append '("kubectl" "config" "view" "--raw" "--minify" "-o" "json")
                                         (and file (list "--kubeconfig" file)))
                                 :output :string :error-output nil))
         (config (parse-json text))
         (cluster (jget config "clusters" 0 "cluster"))
         (user (jget config "users" 0 "user"))
         (context (jget config "contexts" 0 "context")))
    (flet ((file-or-data (file data)
             (or file (and data (write-private-file (base64-decode data))))))
      (make-kube :server (jget cluster "server")
                 :namespace (or (jget context "namespace") "default")
                 :tls (make-tls :ca-file (file-or-data (jget cluster "certificate-authority")
                                                       (jget cluster "certificate-authority-data"))
                                :certificate-file (file-or-data (jget user "client-certificate")
                                                                (jget user "client-certificate-data"))
                                :key-file (file-or-data (jget user "client-key")
                                                        (jget user "client-key-data")))
                 :token (jget user "token")
                 :token-file (jget user "tokenFile")))))

(defun load-kube ()
  (or (in-cluster-kube) (kubeconfig-kube)))

(defun kube-headers (kube)
  (let ((token (or (and (kube-token-file kube)
                        (string-trim '(#\Newline #\Space)
                                     (read-file-into-string (kube-token-file kube))))
                   (kube-token kube))))
    (and token `(("Authorization" . ,(format nil "Bearer ~A" token))))))

(defun api-url (kube path &optional query)
  (format nil "~A~A~@[?~A~]" (string-right-trim "/" (kube-server kube)) path
          (and query (query-string query))))

(defun kube-request (method path &key body query (content-type "application/json")
                                   (kube *kube*) (not-found :error))
  "Call the API. Returns the parsed response; a 404 returns NIL when NOT-FOUND is
NIL, and any other failure signals a KUBE-ERROR."
  (multiple-value-bind (status headers response)
      (http-request method (api-url kube path query)
                    :tls (kube-tls kube)
                    :headers (append (kube-headers kube)
                                     `(("Accept" . "application/json")
                                       ("Content-Type" . ,(and body content-type))))
                    :body (and body (if (stringp body) body (to-json body))))
    (declare (ignore headers))
    (let ((parsed (and (plusp (length response))
                       (ignore-errors (parse-json response)))))
      (cond ((< status 300) parsed)
            ((and (= status 404) (null not-found)) nil)
            (t (error 'kube-error :status status
                                  :reason (jget parsed "reason")
                                  :message (or (jget parsed "message")
                                               (truncate-string (from-utf8 response) 300))))))))

(defun kube-apply (path object &key (manager "multigr8") (kube *kube*))
  "Server-side apply OBJECT at PATH (its own URL, name included)."
  (kube-request "PATCH" path :body object :kube kube
                             :content-type "application/apply-patch+yaml"
                             :query `(("fieldManager" . ,manager) ("force" . "true"))))

(defun kube-merge-patch (path patch &key (kube *kube*))
  (kube-request "PATCH" path :body patch :kube kube
                             :content-type "application/merge-patch+json"))

(defvar *watch-seen* (make-hash-table :test 'equal :synchronized t)
  "When each watched path last heard from the server, an event or a bookmark: its
lag, on the health page.")

(defparameter *watch-grace-seconds* 30
  "How long past its timeoutSeconds a watch waits for the server's closing chunk.")

(defun kube-watch (path handler &key query resource-version (kube *kube*) (timeout-seconds 300))
  "Watch the collection at PATH, calling HANDLER with each event's type and object,
until the server ends the watch, or until it has said nothing for longer than the
server would keep it open. Returns the last resourceVersion seen."
  ;; A quiet collection sends nothing for as long as the server keeps the watch
  ;; open, so a read may wait out timeoutSeconds, plus time for the server's closing
  ;; chunk (multigr8-20k.6). Past that the connection is dead, as one is after the
  ;; laptop it runs on sleeps or changes networks: the watch ends, to be reopened,
  ;; a deadline in this thread as watch-flows has (multigr8-fx2).
  (multiple-value-bind (stream socket)
      (open-connection (api-url kube path) :tls (kube-tls kube))
    (unwind-protect
         (let ((last resource-version))
           (write-head stream
                       (format nil "GET ~A?~A HTTP/1.1"
                               (nth-value 3 (parse-url (api-url kube path)))
                               (query-string (append `(("watch" . "true")
                                                       ("allowWatchBookmarks" . "true")
                                                       ("timeoutSeconds" . ,timeout-seconds))
                                                     (and resource-version
                                                          `(("resourceVersion" . ,resource-version)))
                                                     query)))
                       (append `(("Host" . ,(host-header (kube-server kube)))
                                 ("Accept" . "application/json"))
                               (kube-headers kube)))
           (force-output stream)
           (multiple-value-bind (status headers) (read-status stream)
             (unless (= status 200)
               (let ((body (ignore-errors (parse-json (read-body stream headers)))))
                 (error 'kube-error :status status :reason (jget body "reason")
                                    :message (or (jget body "message") "watch refused"))))
             (setf (gethash (watch-key path) *watch-seen*) (get-universal-time))
             (loop with next = (make-line-reader stream headers)
                   for line = (handler-case
                                  (sb-sys:with-deadline (:seconds (+ timeout-seconds *watch-grace-seconds*))
                                    (funcall next))
                                (sb-sys:deadline-timeout ()
                                  (log-warn "watch ~A: nothing for ~Ds; reopening"
                                            path (+ timeout-seconds *watch-grace-seconds*))
                                  nil))
                   while line
                   when (plusp (length line))
                     do (setf (gethash (watch-key path) *watch-seen*) (get-universal-time))
                        (let* ((event (parse-json line))
                               (type (jget event "type"))
                               (object (jget event "object")))
                          (when (string= type "ERROR")
                            (error 'kube-error :status (or (jget object "code") 500)
                                               :reason (jget object "reason")
                                               :message (or (jget object "message") "watch error")))
                          (when-let (version (jget object "metadata" "resourceVersion"))
                            (setf last version))
                          (unless (string= type "BOOKMARK")
                            (funcall handler type object)))))
           last)
      (ignore-errors (close stream))
      (ignore-errors (usocket:socket-close socket)))))

(defun list-and-watch (path handler &key query (kube *kube*) (on-resync (constantly nil))
                                       (running (constantly t)) (on-failure (constantly nil)))
  "Keep HANDLER told of every object at PATH: a list first (each item as ADDED,
after ON-RESYNC with the listed objects), then watches from its resourceVersion,
listing again when the server says the version is too old. Runs until RUNNING
returns false; errors are logged and retried. ON-FAILURE is called with the error
when a list fails, and with NIL when one succeeds: a watch that ends, or a quiet one
that times out, is listed again, which says whether the cluster is there."
  (loop while (funcall running)
        do (handler-case
               (let* ((list (handler-case (kube-request "GET" path :query query :kube kube)
                              (error (e)
                                (funcall on-failure e)
                                (error e))))
                      (version (jget list "metadata" "resourceVersion"))
                      (items (jlist list "items")))
                 (funcall on-failure nil)
                 (funcall on-resync items)
                 (dolist (item items) (funcall handler "ADDED" item))
                 (loop while (funcall running)
                       do (setf version (kube-watch path handler :query query :kube kube
                                                                 :resource-version version))))
             (kube-error (e)
               (unless (eql (kube-error-status e) 410)
                 (log-warn "watch ~A: ~A" (watch-key path) e)
                 (sleep 5)))
             (error (e)
               (log-warn "watch ~A: ~A" (watch-key path) e)
               (sleep 5)))))

;;; Paths

(defun ns-path (namespace resource &optional name subresource)
  (format nil "/api/v1/namespaces/~A/~A~@[/~A~]~@[/~A~]" namespace resource name subresource))

(defun group-path (group version namespace resource &optional name)
  (format nil "/apis/~A/~A~@[/namespaces/~A~]/~A~@[/~A~]" group version namespace resource name))

(defun object-name (object) (jget object "metadata" "name"))
(defun object-labels (object) (or (jget object "metadata" "labels") (obj)))
(defun object-annotations (object) (or (jget object "metadata" "annotations") (obj)))
(defun annotation (object key) (gethash key (object-annotations object)))
(defun label (object key) (gethash key (object-labels object)))
