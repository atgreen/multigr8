;;;; Builds (multigr8-9ko): a container image built from a session's workspace and
;;;; pushed to its project's path in the registry, for an agent that runs
;;;; multigr8-build.
;;;;
;;;; buildah can't run in the session: gr8's Landlock forbids the mounts a RUN step
;;;; needs. So each build is a Pod of its own beside the session, in its own user
;;;; namespace (hostUsers: false), as root there with only capabilities Pod Security
;;;; baseline allows, under the node's seccomp profile multigr8/builder.json
;;;; (deploy/seccomp), which lets buildah make its own namespaces and mounts. It
;;;; sees only the build's directory of the session's volume, read-only, and holds
;;;; no credential of the agent's: gr8s fences it with the session's hosts, so a host
;;;; a RUN step wants waits for the user as the session's own do, and puts the
;;;; registry's token on its pushes to the project's path only.
;;;;
;;;; The cluster is the record: the Pod (named SESSION-build-XXXXX, labelled with the
;;;; session) and its Gr8Run. The agent asks through the hook port, with its
;;;; session's token, or in its event file when it has no hook URL, and follows the
;;;; Pod's log; the image pushed is the container's termination message.

(in-package #:multigr8)

(defparameter +builder-seccomp-profile+ "multigr8/builder.json")

(defparameter +builder-capabilities+
  '("SETUID" "SETGID" "SETFCAP" "CHOWN" "DAC_OVERRIDE" "FOWNER" "FSETID" "SYS_CHROOT")
  "What buildah needs to map a whole range of IDs in its own namespace and build as
root there, all of which Pod Security baseline allows. Root in the Pod's user
namespace is no one on the node.")

(defparameter +build-script+
  "set -eu
trust=
if [ -r /run/multigr8/trust/egress-ca.pem ]; then
  cp /run/multigr8/trust/egress-ca.pem /etc/pki/ca-trust/source/anchors/gr8s-egress.pem
  update-ca-trust
  # RUN steps trust the egress proxy too: the roots and its CA, mounted read-only
  # where images look for their bundle, and not committed.
  bundle=/etc/pki/tls/certs/ca-bundle.crt
  trust=\"-v $bundle:/etc/pki/tls/certs/ca-bundle.crt:ro -v $bundle:/etc/ssl/certs/ca-certificates.crt:ro\"
fi
# The node may answer for the build's hosts a moment after it starts: wait for the
# registry's name, which is always one of them, a while.
registry_host=${MULTIGR8_REGISTRY%%:*}
for i in $(seq 30); do getent hosts \"$registry_host\" >/dev/null && break; sleep 1; done
mkdir -p /tmp/auth
if [ -n \"${MULTIGR8_REGISTRY_TOKEN:-}\" ]; then
  printf '{\"auths\":{\"%s\":{\"auth\":\"%s\"}}}' \"$MULTIGR8_REGISTRY\" \\
    \"$(printf '%s:%s' \"$MULTIGR8_REGISTRY_USER\" \"$MULTIGR8_REGISTRY_TOKEN\" | base64 -w0)\" > /tmp/auth/auth.json
else
  echo '{}' > /tmp/auth/auth.json
fi
buildah --storage-driver vfs build --isolation chroot $trust -f \"/context/$MULTIGR8_BUILD_FILE\" -t \"$MULTIGR8_IMAGE\" \"$@\" /context
buildah --storage-driver vfs push --authfile /tmp/auth/auth.json --digestfile /tmp/digest \"$MULTIGR8_IMAGE\" \"docker://$MULTIGR8_IMAGE\"
image=\"$MULTIGR8_IMAGE@$(cat /tmp/digest)\"
printf '%s' \"$image\" > /dev/termination-log
echo \"multigr8-build: pushed $image\"
"
  "What a build's container runs: what the agent asked for comes in as arguments and
environment variables, never as part of this text.")

;;; What may be asked for

(defun relative-path-p (path)
  "True when PATH is relative and stays below where it starts: no /, no .., no NUL."
  (and (stringp path) (plusp (length path)) (< (length path) 1024)
       (char/= (char path 0) #\/)
       (not (find (code-char 0) path))
       (notany (lambda (part) (string= part ".."))
               (split-sequence:split-sequence #\/ path))))

(defun image-name-p (name)
  (flet ((lower-or-digit-p (c) (or (char<= #\a c #\z) (char<= #\0 c #\9))))
    (and (stringp name) (< 0 (length name) 129)
         (lower-or-digit-p (char name 0))
         (every (lambda (c) (or (lower-or-digit-p c) (find c "._-"))) name))))

(defun image-tag-p (tag)
  (and (stringp tag) (< 0 (length tag) 129)
       (or (alphanumericp (char tag 0)) (char= (char tag 0) #\_))
       (every (lambda (c) (or (alphanumericp c) (find c "._-"))) tag)
       (every (lambda (c) (< (char-code c) 128)) tag)))

(defun build-arg-p (arg)
  "KEY=VALUE, KEY a shell variable's name."
  (let ((equals (and (stringp arg) (position #\= arg))))
    (and equals (plusp equals) (< (length arg) 4096)
         (not (digit-char-p (char arg 0)))
         (every (lambda (c) (or (and (alphanumericp c) (< (char-code c) 128)) (char= c #\_)))
                (subseq arg 0 equals)))))

(defun build-request (body)
  "What BODY asks to build, as (:context :file :name :tag :args); a bad request when
any of it is something else."
  (let ((context (jget body "context"))
        (file (or (jget body "file") "Containerfile"))
        (name (jget body "name"))
        (tag (or (jget body "tag") "latest"))
        (args (coerce (or (jget body "args") #()) 'list)))
    (unless (relative-path-p context)
      (bad-request "the build's directory must be within the session's home, as a relative path"))
    (unless (relative-path-p file)
      (bad-request "the Containerfile must be within the build's directory, as a relative path"))
    (unless (image-name-p name)
      (bad-request "an image's name is lowercase letters, digits, . _ and -, starting with a letter or digit"))
    (unless (image-tag-p tag)
      (bad-request "a tag is letters, digits, . _ and -, at most 128"))
    (unless (every #'build-arg-p args)
      (bad-request "a build argument is KEY=VALUE"))
    (list :context context :file file :name name :tag tag :args args)))

;;; Names

(defun build-name (session) (format nil "~A-build-~A" session (random-suffix)))

(defun build-session (pod)
  "The session POD, a Pod's name, is a build of, or NIL."
  (let ((at (search "-build-" pod :from-end t)))
    (and at (= (length pod) (+ at 7 5))
         (let ((session (subseq pod 0 at)))
           (and (with-state (gethash session *sessions*)) session)))))

(defun registry-host (registry)
  "REGISTRY's host, as gr8s names hosts: without its port."
  (subseq registry 0 (or (position #\: registry) (length registry))))

(defun build-path-owner (spec session)
  "Whose path a build's image goes in: the session's project, else the session."
  (let ((project (jget spec "project")))
    (if (plusp (length (or project ""))) project session)))

(defun build-image (spec session name tag)
  (format nil "~A/~A/~A:~A" (config-build-registry *config*) (build-path-owner spec session) name tag))

(defun registry-credential (owner tokens)
  "The registry's push credential for OWNER's path, from TOKENS' registry-HOST (no
port: a Secret's keys can't hold a colon), which holds USER:PASSWORD; NIL without
one. The token goes to OWNER's path alone."
  (let* ((registry (config-build-registry *config*))
         (stored (gethash (format nil "registry-~A" (registry-host registry)) tokens))
         (colon (and stored (position #\: stored))))
    (when (and colon (plusp colon) (< (1+ colon) (length stored)))
      (list :key "registry" :env "MULTIGR8_REGISTRY_TOKEN"
            :user (subseq stored 0 colon) :token (subseq stored (1+ colon))
            :hosts (list (registry-host registry))
            :header "authorization" :template "{{ .Token }}" :prefix ""
            :paths (list "=/v2/" (format nil "/v2/~A/" owner))))))

;;; Objects

(defun build-labels (build session)
  (obj +label-managed+ "multigr8" +label-build-of+ session
       ;; Fenced by its own Gr8Run, as a session is by its.
       "gr8s.io/gr8-ask" "true" +gr8-command-label+ "buildah" +gr8-run-label+ build))

(defun build-gr8run (build session hosts credential claim)
  "BUILD's Gr8Run: the HOSTS its session may reach, and the registry's CREDENTIAL."
  (obj "apiVersion" (format nil "~A/~A" +gr8run-group+ +gr8run-version+)
       "kind" "Gr8Run"
       "metadata" (obj "name" build
                       "labels" (obj +label-managed+ "multigr8" +label-build-of+ session)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "spec" (obj "pod" build
                   "command" "buildah"
                   "policy" (obj "hosts" (coerce hosts 'vector)
                                 "credentials" (if credential
                                                   (arr (gr8run-credential build credential))
                                                   :omit)))))

(defun build-secret (build session credential claim)
  (obj "apiVersion" "v1" "kind" "Secret" "type" "Opaque"
       "metadata" (obj "name" (credential-secret-name build (getf credential :key))
                       "labels" (obj +label-managed+ "multigr8" +label-build-of+ session)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "stringData" (obj "token" (getf credential :token))))

(defun builder-pod (build session spec request image env &key claim)
  "BUILD's Pod: REQUEST's directory of SESSION's volume built into IMAGE and pushed;
ENV, the registry's stand-in. Owned by the session's CLAIM, as its Gr8Run and Secret are, so
a session's end takes its build Pods with it instead of leaving them behind."
  (let ((fenced (eq (config-egress *config*) :gr8s))
        (size (find-size (jget spec "size"))))
    (obj "apiVersion" "v1" "kind" "Pod"
         "metadata" (obj "name" build "labels" (build-labels build session)
                         "annotations" (obj (note "image") image)
                         "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
         "spec"
         (obj "restartPolicy" "Never"
              "imagePullSecrets" (image-pull-secrets)
              "hostUsers" nil
              "automountServiceAccountToken" nil
              "enableServiceLinks" nil
              "dnsConfig" (obj "options" (arr (obj "name" "ndots" "value" "1")))
              "terminationGracePeriodSeconds" 10
              "readinessGates" (if fenced (arr (obj "conditionType" "gr8s.io/NetworkReady")) :omit)
              "containers"
              (arr (obj "name" "build" "image" (config-builder-image *config*)
                        "command" (coerce (append (list "sh" "-c" +build-script+ "multigr8-build")
                                                  (loop for arg in (getf request :args)
                                                        collect "--build-arg" collect arg))
                                          'vector)
                        "env" (coerce (append (list (env-var "MULTIGR8_REGISTRY" (config-build-registry *config*))
                                                    (env-var "MULTIGR8_REGISTRY_USER" (or (getf request :user) ""))
                                                    (env-var "MULTIGR8_IMAGE" image)
                                                    (env-var "MULTIGR8_BUILD_FILE" (getf request :file)))
                                              env)
                                      'vector)
                        "securityContext" (obj "runAsUser" 0 "runAsGroup" 0
                                               "allowPrivilegeEscalation" nil
                                               "capabilities" (obj "drop" (arr "ALL")
                                                                   "add" (coerce +builder-capabilities+ 'vector))
                                               "seccompProfile" (obj "type" "Localhost"
                                                                     "localhostProfile" +builder-seccomp-profile+))
                        "resources" (obj "requests" (obj "cpu" (or (and size (size-cpu-request size)) (config-cpu-request *config*))
                                                         "memory" (or (and size (size-memory-request size)) (config-memory-request *config*)))
                                         "limits" (obj "cpu" (or (and size (size-cpu-limit size)) (config-cpu-limit *config*))
                                                       "memory" (or (and size (size-memory-limit size)) (config-memory-limit *config*))))
                        "volumeMounts" (coerce (append (list (obj "name" "workspace" "mountPath" "/context"
                                                                  "subPath" (getf request :context) "readOnly" t)
                                                             (obj "name" "storage" "mountPath" "/var/lib/containers"))
                                                       (and fenced (list (obj "name" "egress-trust"
                                                                              "mountPath" "/run/multigr8/trust"
                                                                              "readOnly" t))))
                                               'vector)))
              "volumes"
              (coerce (append (list (obj "name" "workspace" "persistentVolumeClaim" (obj "claimName" session "readOnly" t))
                                    (obj "name" "storage" "emptyDir" (obj)))
                              (and fenced
                                   (list (obj "name" "egress-trust"
                                              "projected" (obj "sources"
                                                               (arr (obj "clusterTrustBundle"
                                                                         (obj "name" "gr8s-egress"
                                                                              "path" "egress-ca.pem"
                                                                              "optional" t))))))))
                      'vector)))))

;;; Starting, following and finishing

(defun start-build (session body)
  "Build what BODY asks of SESSION's workspace; (values build image)."
  (with-session-cluster (session)
    (unless (eq (config-egress *config*) :gr8s)
      (bad-request "builds need gr8s egress: a build's RUN steps are fenced as the session is"))
    (unless (config-build-registry *config*)
      (bad-request "builds aren't set up: the GUI has no MULTIGR8_BUILD_REGISTRY"))
    (let* ((request (build-request body))
           (claim (or (get-claim session) (bad-request "no session ~A" session)))
           (spec (claim-spec claim))
           (image (build-image spec session (getf request :name) (getf request :tag)))
           (build (build-name session))
           (credential (registry-credential (build-path-owner spec session) (read-credentials)))
           (hosts (remove-duplicates (append (session-hosts spec (approved-hosts claim))
                                             (list (registry-host (config-build-registry *config*))))
                                     :test #'string-equal :from-end t)))
      (handler-bind ((error (lambda (e)
                              (log-warn "build ~A: ~A" build e)
                              (release-build build))))
        (when credential
          (kube-request "POST" (ns-path (sessions-namespace) "secrets")
                        :body (build-secret build session credential claim)))
        (kube-apply (gr8run-path build) (build-gr8run build session hosts credential claim))
        (let ((env (wait-for-stand-ins build)))
          (kube-request "POST" (ns-path (sessions-namespace) "pods")
                        :body (builder-pod build session spec
                                         (list* :user (getf credential :user) request)
                                         image env :claim claim))))
      (updating (record session)
        (timeline-add record "build" (format nil "building ~A (~A)" image build)))
      (log-info "session ~A: build ~A of ~A" session build image)
      (values build image))))

(defun release-build (build)
  "Remove what fenced BUILD, by name: its Gr8Run and its credential's Secret."
  (ignore-errors (kube-request "DELETE" (gr8run-path build) :not-found nil))
  (ignore-errors (kube-request "DELETE" (ns-path (sessions-namespace) "secrets"
                                                 (credential-secret-name build "registry"))
                               :not-found nil)))

(defun build-outcome (pod)
  "POD's build as JSON: its phase, and once it has pushed, the image by digest."
  (let* ((phase (jget pod "status" "phase"))
         (terminated (jget (find "build" (coerce (or (jget pod "status" "containerStatuses") #()) 'list)
                                 :key (lambda (s) (jget s "name")) :test #'equal)
                           "state" "terminated"))
         (message (and terminated (jget terminated "message"))))
    (obj "phase" (or phase "Pending")
         "image" (if (and (equal phase "Succeeded") (plusp (length (or message "")))) message :null)
         "exitCode" (if terminated (jget terminated "exitCode") :null))))

(defun build-pod-of (session build)
  "BUILD's Pod, when it is one of SESSION's builds."
  (unless (equal (build-session build) session) (bad-request "no build ~A of ~A" build session))
  (or (get-pod build) (bad-request "no build ~A" build)))

(defun build-event (type pod)
  "A build's Pod changed: once it is done, its fencing goes, and its session's
timeline says what it made."
  (let ((session (label pod +label-build-of+))
        (build (object-name pod)))
    (when (and session (not (string= type "DELETED"))
               (member (jget pod "status" "phase") '("Succeeded" "Failed") :test #'equal))
      (release-build build)
      (updating (record session)
        (unless (find-if (lambda (event) (and (equal (second event) "build")
                                              (search build (third event))
                                              (not (starts-with-p "building" (third event)))))
                         (session-events record))
          (let ((outcome (build-outcome pod)))
            (timeline-add record "build"
                          (if (stringp (jget outcome "image"))
                              (format nil "built ~A (~A)" (jget outcome "image") build)
                              (format nil "build ~A failed" build)))))))))

(defun follow-build-log (session build on-line)
  "Call ON-LINE with each line of BUILD's log, a string with its newline, until the
build ends."
  (with-session-cluster (session)
    (build-pod-of session build)
    ;; The log is there once the container has started, after its image is pulled.
    (loop repeat 1800
          for pod = (get-pod build)
          until (or (null pod) (not (equal (jget pod "status" "phase") "Pending")))
          do (sleep 1))
    (multiple-value-bind (stream socket)
        (open-connection (api-url *kube* "/") :tls (kube-tls *kube*))
      (unwind-protect
           (progn
             (write-head stream (format nil "GET ~A?follow=true&container=build HTTP/1.1"
                                        (ns-path (sessions-namespace) "pods" build "log"))
                         (append `(("Host" . ,(host-header (kube-server *kube*))))
                                 (kube-headers *kube*)))
             (force-output stream)
             (multiple-value-bind (status headers) (read-status stream)
               (if (= status 200)
                   (loop with next = (make-line-reader stream headers)
                         for line = (funcall next)
                         while line
                         do (funcall on-line (format nil "~A~%" line)))
                   (funcall on-line (format nil "multigr8-build: no log (~D)~%" status)))))
        (ignore-errors (close stream))
        (ignore-errors (usocket:socket-close socket))))))

(defun serve-build-log (request session build)
  "Stream BUILD's log to the agent's multigr8-build until the build ends."
  (build-pod-of session build)
  (let ((out (request-stream request)))
    (write-head out "HTTP/1.1 200 OK" '(("Content-Type" . "text/plain; charset=utf-8")
                                        ("Cache-Control" . "no-store") ("Connection" . "close")))
    (force-output out)
    (follow-build-log session build (lambda (line)
                                      (write-sequence (utf8 line) out)
                                      (force-output out)))
    (force-output out)))

;;; Builds asked for in a session's event file (multigr8-9j9.1), for a session with
;;; no hook URL: the request is a "build" line, and the answer, the log and the
;;; outcome are written back into its container under /tmp/multigr8-builds/ID,
;;; through the cluster's API, as the hook port would answer them.

(defparameter +build-replies+ "/tmp/multigr8-builds/")

(defparameter +build-wait-seconds+ (* 6 3600) "How long a build may run before it is given up on.")

(defun build-id-p (id)
  (and (stringp id) (<= 8 (length id) 40)
       (every (lambda (c) (or (char<= #\a c #\z) (char<= #\0 c #\9))) id)))

(defun write-session-file (session path text)
  "Write TEXT to PATH in SESSION's container, whole or not at all."
  (with-session-cluster (session)
    (multiple-value-bind (output failure)
        (exec-run (sessions-namespace) session "agent"
                  (list "sh" "-c" "mkdir -p \"$(dirname \"$1\")\" && cat > \"$1.new\" && mv -f \"$1.new\" \"$1\""
                        "write" path)
                  :input (utf8 text) :max 4096)
      (when failure (error "writing ~A in ~A: ~A ~A" path session failure output)))))

(defun copy-build-log (session build path)
  "Append BUILD's log to PATH in SESSION's container as it comes, until it ends."
  (with-session-cluster (session)
    (let ((exec (open-exec (sessions-namespace) session "agent"
                           (list "sh" "-c" "cat >> \"$1\"" "log" path))))
      (unwind-protect
           (progn
             (follow-build-log session build (lambda (line) (exec-write exec (utf8 line))))
             (exec-close-stdin exec)
             ;; Until cat has written the last of it.
             (exec-pump exec (lambda (output) (declare (ignore output)))))
        (exec-close exec)))))

(defun build-from-events (session body)
  "Run the build session SESSION's event BODY asks for, answering in its container."
  (with-session-cluster (session)
    (let* ((request (ignore-errors (parse-json body)))
           (id (and (hash-table-p request) (jget request "id"))))
      (if (not (build-id-p id))
          (note-hook-line-dropped)
          (let ((reply (concatenate 'string +build-replies+ id))
                (started nil))
            (handler-case
                (multiple-value-bind (build image) (start-build session request)
                  (write-session-file session (concatenate 'string reply ".json")
                                      (to-json (obj "build" build "image" image)))
                  (setf started t)
                  (copy-build-log session build (concatenate 'string reply ".log"))
                  (let ((pod (loop repeat (floor +build-wait-seconds+ 2)
                                   for pod = (get-pod build)
                                   until (or (null pod)
                                             (member (jget pod "status" "phase") '("Succeeded" "Failed")
                                                     :test #'equal))
                                   do (sleep 2)
                                   finally (return pod))))
                    (write-session-file session (concatenate 'string reply ".outcome")
                                        (to-json (if pod (build-outcome pod) (obj "phase" "Failed"))))))
              (bad-request (e)
                (write-session-file session (concatenate 'string reply ".json")
                                    (to-json (obj "error" (bad-request-message e)))))
              ;; Whatever else went wrong, multigr8-build hears that it did.
              (error (e)
                (log-warn "session ~A: build ~A: ~A" session id e)
                (ignore-errors
                 (write-session-file session (concatenate 'string reply (if started ".outcome" ".json"))
                                     (to-json (if started
                                                  (obj "phase" "Failed")
                                                  (obj "error" "multigr8 couldn't start the build"))))))))))))
