;;;; Sessions: one PersistentVolumeClaim and, while it runs, one Pod.
;;;;
;;;; The claim is the session's durable record. Its annotations hold everything
;;;; needed to make the Pod again (repository, branch, agent, title, prompt,
;;;; extra hosts) and whether the session should be running, so stopping deletes
;;;; only the Pod, and a Pod lost with its node is made again on the same claim.

(in-package #:multigr8)

(defstruct config
  ;; Where sessions live: multigr8-agents in a real install.
  (namespace nil)
  (image "ghcr.io/atgreen/multigr8-agent:latest")
  ;; A ConfigMap holding the development toolkit (scripts/dev-toolkit.sh),
  ;; for a cluster without the agent image; the session then runs on TOOLKIT-IMAGE.
  (toolkit nil)
  (toolkit-image "registry.fedoraproject.org/fedora-toolbox:44")
  ;; The gr8 image (ideally pinned by digest): set, each session's agent runs under
  ;; gr8 --in-pod, mounted from it as an image volume (multigr8-1uy.7).
  (gr8-image nil)
  ;; How the agent's container gets gr8: :copy, an init container copies it into an
  ;; emptyDir (Pod Security restricted allows no image volume, multigr8-1uy.14), or
  ;; :image, mounted as an image volume.
  (gr8-mount :copy)
  ;; What its projects' namespaces are named with, cluster-wide: a second install on
  ;; the cluster takes another (multigr8-ejs).
  (project-prefix "mg8-")
  ;; Where multigr8-build pushes, HOST[:PORT]; NIL, builds are off (multigr8-9ko).
  (build-registry nil)
  ;; The S3 service: where the GUI reaches it to make buckets and keys, and where
  ;; sessions do; NIL, no buckets (multigr8-kdw.12).
  (s3-endpoint nil)
  (s3-session-endpoint "http://s3.gr8s.internal:9000")
  ;; An S3 service's STS and how keys are asked of it: RustFS's own, or a cloud
  ;; provider's, AWS's say, with its region, the role keys are for, a prefix that
  ;; makes bucket names its own, and how long its keys may last (multigr8-7g0).
  (s3-sts-endpoint nil)
  (s3-region "us-east-1")
  (s3-role-arn "arn:aws:iam::multigr8:role/session")
  (s3-bucket-prefix "")
  (s3-key-seconds 43200)
  (builder-image "quay.io/buildah/stable:v1.38.0")
  ;; Secrets in the sessions' namespace its Pods pull images with; and ECR, a
  ;; plist (:secret :region :endpoint), whose short-lived pull Secret the GUI keeps
  ;; fresh (registries.lisp; multigr8-fa1).
  (image-pull-secrets '())
  (ecr nil)
  (storage "10Gi")
  (storage-class nil)
  (cpu-request "500m") (memory-request "1Gi")
  (cpu-limit "2") (memory-limit "4Gi")
  ;; How session Pods reach the GUI's hook endpoint.
  (hook-url nil)
  ;; The key session tokens and login cookies are made with.
  (secret nil)
  ;; :gr8s to fence sessions with gr8s policy, :none to leave
  ;; them to whatever the namespace already enforces.
  (egress :none)
  (git-name "multigr8 agent")
  (git-email "agent@multigr8.invalid")
  ;; Where the GUI keeps flow history and its key.
  (data-directory nil)
  (port 8080)
  ;; The port session Pods post hooks to; NIL serves them on PORT too.
  (hook-port nil)
  (address "0.0.0.0")
  ;; Where the hook port listens; NIL, ADDRESS. A GUI run outside the cluster can
  ;; offer sessions its hooks without offering them its pages.
  (hook-address nil)
  (password-hash nil)
  ;; The GUI's own origin, for the WebSocket Origin check.
  (origin nil)
  ;; An ntfy topic or webhook to post notifications to.
  (notify-url nil)
  ;; Where notifications link to.
  (public-url nil)
  ;; At most this many sessions run at once; more wait in a queue. NIL: no limit.
  (max-running nil)
  ;; Size classes beyond the standard one: a list of SIZE structures.
  (sizes '()))

(defstruct size
  "A class of session: its resources, and the nodes it may run on (a heavier
class can be pinned to a bigger second node)."
  name cpu-request memory-request cpu-limit memory-limit node-selector)

(defun parse-sizes (json)
  "Size classes from MULTIGR8_SIZES: {\"large\": {\"cpu\": \"8\", \"memory\": \"16Gi\",
\"nodeSelector\": {...}}, ...}. A class's requests equal its limits unless it
names cpuRequest or memoryRequest."
  (let ((table (parse-json json)) (sizes '()))
    (maphash (lambda (name class)
               (push (make-size :name name
                                :cpu-limit (jget class "cpu") :memory-limit (jget class "memory")
                                :cpu-request (or (jget class "cpuRequest") (jget class "cpu"))
                                :memory-request (or (jget class "memoryRequest") (jget class "memory"))
                                :node-selector (jget class "nodeSelector"))
                     sizes))
             table)
    (sort sizes #'string< :key #'size-name)))


(defvar *config* (make-config))

;;; Clusters (multigr8-j31; clusters.lisp): what requests go to is bound around
;;; what is done for one cluster's sessions.

(defstruct cluster
  name kube config
  ;; The projects whose sessions start here (multigr8-j31.2).
  (projects '())
  ;; Why it can't be reached now, a string; NIL while it can.
  (failure nil))

(defun home-cluster () (first *clusters*))

(defun call-with-cluster (cluster function)
  (if cluster
      (let ((*cluster* cluster)
            (*kube* (cluster-kube cluster))
            (*config* (cluster-config cluster)))
        (funcall function))
      (funcall function)))

(defmacro with-cluster ((cluster) &body body)
  "BODY with requests going to CLUSTER; NIL leaves them where they go now."
  `(call-with-cluster ,cluster (lambda () ,@body)))

(defmacro with-home (&body body)
  "BODY on the GUI's own cluster, where its own state is."
  `(with-cluster ((home-cluster)) ,@body))

(defmacro with-session-cluster ((name) &body body)
  "BODY with requests going to session NAME's cluster."
  `(with-cluster ((cluster-of ,name)) ,@body))


(defun find-size (name)
  (and name (plusp (length name))
       (find name (config-sizes *config*) :key #'size-name :test #'string=)))

(defparameter +label-managed+ "app.kubernetes.io/managed-by")
(defparameter +label-session+ "multigr8.gr8s.io/session")
(defparameter +label-agent+ "multigr8.gr8s.io/agent")
(defparameter +label-mission+ "multigr8.gr8s.io/mission")
(defparameter +label-build-of+ "multigr8.gr8s.io/build-of"
  "On a build's Pod, Gr8Run and Secret: the session it is a build of (multigr8-9ko).")
(defparameter +annotation-prefix+ "multigr8.gr8s.io/")
(defparameter +selector+ (format nil "~A=multigr8" +label-managed+))

(defun note (name) (concatenate 'string +annotation-prefix+ name))

;;; Agents

(defstruct agent
  name command (resume nil) hosts (login nil) description)

(defparameter *agents*
  (list (make-agent :name "claude" :description "Claude Code"
                    ;; What Claude Code reaches (code.claude.com/docs/en/network-config):
                    ;; the API; logging in and refreshing (claude.com redirects to
                    ;; claude.ai, SSO); updates; release notes; claude.ai's MCP
                    ;; connectors; its docs; Datadog, for its metrics and error reports.
                    :hosts '("api.anthropic.com"
                             "claude.ai" "claude.com" "platform.claude.com" "sso.claude.com"
                             "downloads.claude.ai" "raw.githubusercontent.com"
                             "mcp-proxy.anthropic.com" "code.claude.com"
                             "http-intake.logs.us5.datadoghq.com" "browser-intake-us5-datadoghq.com")
                    :login "claude")
        (make-agent :name "codex" :description "OpenAI Codex CLI"
                    :hosts '("chatgpt.com" "auth.openai.com" "api.openai.com")
                    :login "codex")
        (make-agent :name "bash" :description "A shell, for trying things"
                    :hosts '()))
  "The agents a session can run. Hosts are what each needs beyond the git host;
a session adds its project's registries.")

(defun find-agent (name)
  (find name *agents* :key #'agent-name :test #'string=))

;;; Validation

(define-condition bad-request (error)
  ((message :initarg :message :reader bad-request-message))
  (:report (lambda (c s) (write-string (bad-request-message c) s))))

(defun bad-request (control &rest arguments)
  (error 'bad-request :message (apply #'format nil control arguments)))

(defun valid-hostname-p (host)
  "A DNS name, optionally starting with *. for its subdomains."
  (let ((name (if (starts-with-p "*." host) (subseq host 2) host)))
    (and (< 0 (length name) 254)
         (find #\. name)
         (every (lambda (label)
                  (and (< 0 (length label) 64)
                       (every (lambda (c) (or (alphanumericp c) (char= c #\-))) label)
                       (char/= (char label 0) #\-)
                       (char/= (char label (1- (length label))) #\-)))
                (split-sequence:split-sequence #\. name))
         (every (lambda (c) (< (char-code c) 128)) name))))

(defun valid-branch-p (branch)
  "A conservative subset of git's rules for a new branch name."
  (and (< 0 (length branch) 200)
       (every (lambda (c) (or (alphanumericp c) (find c "-_./"))) branch)
       (every (lambda (c) (< (char-code c) 128)) branch)
       (not (search ".." branch))
       (not (search "//" branch))
       (not (find (char branch 0) "-./"))
       (not (find (char branch (1- (length branch))) "./"))
       (not (search ".lock" branch :from-end t :start2 (max 0 (- (length branch) 5))))))

(defun repo-host (repo)
  "The host of an https git URL, or NIL."
  (and (starts-with-p "https://" repo)
       (ignore-errors (nth-value 1 (parse-url repo)))))

(defun validate-spec (spec)
  "Check a new session's SPEC (a JSON object from the form); signal BAD-REQUEST."
  (let ((agent (jget spec "agent"))
        (repo (or (jget spec "repo") ""))
        (branch (or (jget spec "branch") ""))
        (title (or (jget spec "title") "")))
    (unless (find-agent agent) (bad-request "unknown agent ~S" agent))
    (unless (or (string= repo "")
                (and (repo-host repo) (valid-hostname-p (repo-host repo))
                     (not (find-if (lambda (c) (or (char= c #\Space) (char< c #\Space))) repo))))
      (bad-request "the repository must be an https:// URL"))
    (unless (or (string= branch "") (valid-branch-p branch))
      (bad-request "~S is not a branch name multigr8 will make" branch))
    (when (> (length title) 200) (bad-request "the title is too long"))
    (when (> (length (or (jget spec "prompt") "")) 20000) (bad-request "the prompt is too long"))
    (let ((size (jget spec "size")))
      (unless (or (null size) (string= size "") (string= size "standard") (find-size size))
        (bad-request "unknown size ~S" size)))
    (let ((image (jget spec "image")))
      (unless (or (null image) (equal image "") (valid-image-p image))
        (bad-request "~S is not an image reference" image)))
    (let ((login (jget spec "login")))
      (unless (or (null login) (string= login "") (equal login agent))
        (bad-request "a session logs in only its own agent")))
    (let ((start-at (jget spec "startAt")))
      (unless (or (null start-at) (string= start-at "") (parse-iso-time start-at))
        (bad-request "startAt must be a UTC time such as 2026-12-01T09:00:00Z")))
    (dolist (host (jlist spec "hosts"))
      (unless (and (stringp host) (valid-hostname-p host))
        (bad-request "~S is not a hostname" host)))
    spec))

;;; Names and tokens

(defun session-name-for (spec)
  (let ((base (slug (or (let ((title (jget spec "title"))) (and title (plusp (length title)) title))
                        (jget spec "branch") (jget spec "agent"))
                    :max 30)))
    (format nil "s-~@[~A-~]~A" (and (plusp (length base)) base) (random-suffix 5))))

(defun hook-token (session)
  "The token SESSION's hooks present: derived from the GUI's key, so it needs no
storage, and different for every session."
  (base64-encode (hmac-sha256 (config-secret *config*) (format nil "hook:~A" session)) :url t))

;;; Objects

(defun session-labels (name agent &optional mission)
  "A session's labels; MISSION, a Mission's name, when it is one of its sessions."
  (let ((labels (obj +label-managed+ "multigr8" +label-session+ name +label-agent+ agent)))
    (when (and mission (plusp (length mission)))
      (setf (gethash +label-mission+ labels) mission))
    labels))

(defun spec-annotations (spec)
  (obj (note "title") (or (jget spec "title") "")
       (note "repo") (or (jget spec "repo") "")
       (note "branch") (or (jget spec "branch") "")
       (note "base") (or (jget spec "base") "")
       (note "agent") (jget spec "agent")
       (note "prompt") (or (jget spec "prompt") "")
       (note "hosts") (to-json (coerce (jlist spec "hosts") 'vector))
       (note "size") (or (jget spec "size") "")
       (note "start-at") (or (jget spec "startAt") "")
       (note "agent-session") (or (jget spec "agentSession") "")
       (note "mission") (or (jget spec "mission") "")
       (note "tags") (to-json (coerce (jlist spec "tags") 'vector))
       (note "login") (or (jget spec "login") "")
       (note "project") (or (jget spec "project") "")
       (note "image") (or (jget spec "image") "")
       (note "created") (iso-time)
       (note "desired") (or (jget spec "desired") "running")))

(defun repo-project (repo)
  "A repository's project name, its last two path parts without .git (owner/repo on
GitHub, group/repo elsewhere), or NIL for none (multigr8-bl1.1)."
  (let* ((path (and (stringp repo) (plusp (length repo))
                    (string-trim "/" (or (nth-value 3 (ignore-errors (parse-url repo))) ""))))
         (path (if (and path (alexandria:ends-with-subseq ".git" path)) (subseq path 0 (- (length path) 4)) path))
         (parts (and path (remove "" (split-sequence:split-sequence #\/ path) :test #'string=))))
    (when (>= (length parts) 2)
      (format nil "~{~A~^/~}" (last parts 2)))))

(defun claim-spec (claim)
  "The session spec recorded on CLAIM."
  (flet ((a (key) (or (annotation claim (note key)) "")))
    (obj "name" (object-name claim)
         "title" (a "title") "repo" (a "repo") "branch" (a "branch") "base" (a "base")
         "agent" (a "agent") "prompt" (a "prompt")
         "hosts" (or (ignore-errors (parse-json (a "hosts"))) #())
         "size" (a "size") "startAt" (a "start-at") "agentSession" (a "agent-session")
         "mission" (a "mission") "tags" (or (ignore-errors (parse-json (a "tags"))) #())
         "login" (a "login")
         "project" (a "project")
         "image" (a "image")
         "created" (a "created") "desired" (a "desired"))))

(defun build-claim (name spec &key owner)
  "The claim of session NAME. OWNER, an AgentSession, makes the claim go with it."
  (obj "apiVersion" "v1" "kind" "PersistentVolumeClaim"
       "metadata" (obj "name" name
                       "labels" (session-labels name (jget spec "agent") (jget spec "mission"))
                       "annotations" (spec-annotations spec)
                       "ownerReferences"
                       (if owner
                           (arr (obj "apiVersion" (jget owner "apiVersion") "kind" (jget owner "kind")
                                     "name" (object-name owner) "uid" (jget owner "metadata" "uid")
                                     "blockOwnerDeletion" nil))
                           :omit))
       "spec" (obj "accessModes" (arr "ReadWriteOnce")
                   "storageClassName" (or (config-storage-class *config*) :omit)
                   "resources" (obj "requests" (obj "storage" (config-storage *config*))))))

(defun env-var (name value)
  (obj "name" name "value" value))

(defparameter +home+ "/home/agent")
(defparameter +hook-events-file+ (concatenate 'string +home+ "/.multigr8/events")
  "Where a session's multigr8-hook appends its events when no hook URL is set (multigr8-ten).")
(defparameter +tmux-socket+ "/tmp/multigr8.tmux")
(defparameter +toolkit-bin+ "/home/agent/.multigr8/toolkit/bin/")

(defun session-tmux ()
  "The tmux a session runs, as a command prefix."
  (list (if (config-toolkit *config*) (concatenate 'string +toolkit-bin+ "tmux") "tmux")
        "-S" +tmux-socket+))

(defparameter +gr8-binary+ "/opt/gr8/gr8")
(defparameter +gr8-command-label+ "gr8s.io/gr8-command"
  "Marks a gr8 sandbox to gr8s, naming its command, as gr8 labels the Pods it makes.")
(defparameter +gr8-run-label+ "gr8s.io/gr8-run"
  "A gr8 run's Pod name, which its Gr8Run's policy selects it by.")

(defun label-value (string)
  "STRING as a label value, as gr8's LabelValue makes one: other characters become
-, at most 63, no -, _ or . at either end; unknown if nothing is left."
  (let* ((value (map 'string (lambda (c) (if (or (and (alphanumericp c) (< (char-code c) 128)) (find c "-_.")) c #\-))
                     string))
         (value (string-trim "-_." (subseq value 0 (min 63 (length value))))))
    (if (string= value "") "unknown" value)))

(defun default-session-image ()
  "The image a session starts from when nothing names one: the development toolkit's
host image, else the agent image."
  (if (config-toolkit *config*) (config-toolkit-image *config*) (config-image *config*)))

(defun session-image (spec)
  "The image SPEC's session starts from (multigr8-kdw.4): its own, else its project's
default, else the GUI's."
  (flet ((given (value) (and (stringp value) (plusp (length value)) value)))
    (or (given (jget spec "image"))
        (given (project-default-image (jget spec "project")))
        (default-session-image))))

(defun valid-image-p (image)
  "A container image reference, as far as it can be told apart from anything else."
  (and (stringp image) (< 0 (length image) 256)
       (every (lambda (c) (or (alphanumericp c) (find c "._/:@-"))) image)
       (every (lambda (c) (< (char-code c) 128)) image)))

(defun pod-image-digest (pod)
  "The image, by digest, POD's agent container runs, or NIL before it is known."
  (let* ((status (find "agent" (coerce (or (jget pod "status" "containerStatuses") #()) 'list)
                       :key (lambda (s) (jget s "name")) :test #'equal))
         (id (and status (jget status "imageID")))
         (at (and (stringp id) (search "://" id)))
         (id (if at (subseq id (+ at 3)) id)))
    (and (stringp id) (search "@sha256:" id) id)))

(defun restricted-security-context ()
  (obj "allowPrivilegeEscalation" nil "capabilities" (obj "drop" (arr "ALL"))))

(defun build-pod (name spec &key credentials login refused)
  "The Pod for session NAME, from its SPEC. CREDENTIALS are extra environment
variables (stand-ins, from egress.lisp); LOGIN, (path . file), a stored login's
file with placeholders for the session to start with (logins.lisp)."
  (let* ((toolkit (config-toolkit *config*))
         (image (session-image spec))
         (fenced (eq (config-egress *config*) :gr8s))
         (agent (jget spec "agent"))
         (common-env (list (env-var "HOME" +home+)
                           (env-var "MULTIGR8_SESSION" name)
                           (env-var "MULTIGR8_GIT_NAME" (config-git-name *config*))
                           (env-var "MULTIGR8_GIT_EMAIL" (config-git-email *config*))))
         (clone-env (append common-env
                            (list (env-var "MULTIGR8_REPO" (jget spec "repo"))
                                  (env-var "MULTIGR8_BRANCH" (jget spec "branch"))
                                  (env-var "MULTIGR8_BASE" (jget spec "base")))
                            (and toolkit (list (env-var "MULTIGR8_TOOLKIT" "/toolkit/toolkit.txz")))
                            credentials))
         (agent-env (append common-env
                            (list (env-var "TERM" "xterm-256color")
                                  (env-var "COLORTERM" "truecolor")
                                  (env-var "LANG" "C.UTF-8")
                                  ;; With the project's lessons as of this start (multigr8-uuz.3).
                                  (env-var "MULTIGR8_PROMPT"
                                           (prompt-with-lessons (jget spec "prompt") (jget spec "repo")
                                                                (project-lessons (repo-project (jget spec "repo")))))
                                  (env-var "MULTIGR8_HOOK_URL" (or (config-hook-url *config*) ""))
                                  (env-var "MULTIGR8_HOOK_FILE" +hook-events-file+)
                                  ;; Its volume's size, as claimed: df in the Pod may show
                                  ;; the node's disk under it (multigr8-dmy.23).
                                  (env-var "MULTIGR8_HOME_SIZE" (config-storage *config*))
                                  (env-var "MULTIGR8_HOOK_TOKEN" (hook-token name)))
                            ;; multigr8-build works here: the agent is told of it
                            ;; (multigr8-9ko).
                            (and fenced (config-build-registry *config*)
                                 (list (env-var "MULTIGR8_BUILDS" "1")))
                            ;; Its project's bucket, with keys the GUI writes in
                            ;; (multigr8-kdw.12, multigr8-7p3).
                            (and fenced (config-s3-endpoint *config*)
                                 (plusp (length (or (jget spec "project") "")))
                                 (list (env-var "MULTIGR8_S3_ENDPOINT" (config-s3-session-endpoint *config*))
                                       (env-var "MULTIGR8_BUCKET" (project-bucket (jget spec "project")))
                                       (env-var "AWS_CONFIG_FILE" (concatenate 'string +home+ "/.multigr8/aws-config"))
                                       (env-var "AWS_ENDPOINT_URL" (config-s3-session-endpoint *config*))
                                       (env-var "AWS_REGION" (config-s3-region *config*))
                                       (env-var "RCLONE_CONFIG_S3_TYPE" "s3")
                                       (env-var "RCLONE_CONFIG_S3_PROVIDER" "Other")
                                       (env-var "RCLONE_CONFIG_S3_ENV_AUTH" "true")
                                       (env-var "RCLONE_CONFIG_S3_ENDPOINT" (config-s3-session-endpoint *config*))))
                            ;; Its project's namespace, reached through gr8s as its
                            ;; ServiceAccount; the token is gr8s's to add (multigr8-kdw.2).
                            (and fenced (plusp (length (or (jget spec "project") "")))
                                 (list (env-var "MULTIGR8_KUBE_NAMESPACE" (project-namespace (jget spec "project")))
                                       (env-var "KUBECONFIG" (concatenate 'string +home+ "/.kube/config"))))
                            (and login (list (env-var "MULTIGR8_LOGIN_PATH" (car login))
                                             (env-var "MULTIGR8_LOGIN_FILE" (cdr login))))
                            credentials))
         (size (find-size (jget spec "size")))
         ;; Every container's, init ones too: the namespace's quota needs limits on
         ;; each, and an init container's count toward the Pod's alongside the agent's.
         (resources (obj "requests" (obj "cpu" (or (and size (size-cpu-request size)) (config-cpu-request *config*))
                                         "memory" (or (and size (size-memory-request size))
                                                      (config-memory-request *config*)))
                         "limits" (obj "cpu" (or (and size (size-cpu-limit size)) (config-cpu-limit *config*))
                                       "memory" (or (and size (size-memory-limit size))
                                                    (config-memory-limit *config*)))))
         (home-mount (obj "name" "home" "mountPath" +home+))
         (trust-mount (obj "name" "egress-trust" "mountPath" "/run/multigr8/trust" "readOnly" t))
         (mounts (append (list home-mount) (and fenced (list trust-mount))))
         (labels (session-labels name agent (jget spec "mission")))
         (gr8 (config-gr8-image *config*))
         (gr8-copied (and gr8 (eq (config-gr8-mount *config*) :copy)))
         (session-command (list (if toolkit
                                    (concatenate 'string +toolkit-bin+ "multigr8-session")
                                    "multigr8-session")
                                agent)))
    ;; Fenced, the Pod is a gr8 run's to gr8s: its Gr8Run's policy selects it by
    ;; gr8s.io/gr8-run, and the node holds its network until that policy is in force.
    (when fenced
      (setf (gethash "gr8s.io/gr8-ask" labels) "true"
            (gethash +gr8-command-label+ labels) (label-value agent)
            (gethash +gr8-run-label+ labels) name)
      ;; What was refused stays refused in a new Pod.
      (dolist (host refused)
        (setf (gethash (refuse-label host) labels) "true")))
    (obj "apiVersion" "v1" "kind" "Pod"
         "metadata" (obj "name" name "labels" labels
                         "annotations" (obj (note "title") (or (jget spec "title") "")))
         "spec"
         (obj "restartPolicy" "Never"
              "imagePullSecrets" (image-pull-secrets)
              "nodeSelector" (or (and size (size-node-selector size)) :omit)
              "automountServiceAccountToken" nil
              "enableServiceLinks" nil
              ;; github.com is github.com: with Kubernetes' ndots 5 it was tried with the
              ;; node's search domains first, and a network that answers every name
              ;; under its own sent the clone elsewhere (multigr8-dmy.20).
              "dnsConfig" (obj "options" (arr (obj "name" "ndots" "value" "1")))
              "terminationGracePeriodSeconds" 10
              "readinessGates" (if fenced (arr (obj "conditionType" "gr8s.io/NetworkReady")) :omit)
              "securityContext" (obj "runAsNonRoot" t "runAsUser" 1000 "runAsGroup" 1000
                                     "fsGroup" 1000
                                     "seccompProfile" (obj "type" "RuntimeDefault"))
              "initContainers"
              (coerce
               (append
                (list (obj "name" "clone" "image" image
                        "command" (if toolkit
                                      (arr "sh" "-c" "mkdir -p /tmp/tk && tar -C /tmp/tk -xJf /toolkit/toolkit.txz && exec /tmp/tk/bin/multigr8-clone")
                                      (arr "multigr8-clone"))
                        "env" (coerce clone-env 'vector)
                        "securityContext" (restricted-security-context)
                        "resources" resources
                        "volumeMounts" (coerce (append mounts
                                                       (and toolkit (list (obj "name" "toolkit" "mountPath" "/toolkit" "readOnly" t))))
                                               'vector)))
                (and gr8-copied
                     (list (obj "name" "gr8" "image" gr8 "imagePullPolicy" "IfNotPresent"
                                "command" (arr "/gr8" "--install" "/opt/gr8")
                                "securityContext" (restricted-security-context)
                                "resources" (obj "requests" (obj "cpu" "10m" "memory" "32Mi")
                                                 "limits" (obj "cpu" "200m" "memory" "64Mi"))
                                "volumeMounts" (arr (obj "name" "gr8" "mountPath" "/opt/gr8"))))))
               'vector)
              "containers"
              (arr (obj "name" "agent" "image" image
                        "command" (coerce (if gr8
                                              (list* +gr8-binary+ "--in-pod" "--cwd" +home+ "--" session-command)
                                              session-command)
                                          'vector)
                        "workingDir" +home+
                        "env" (coerce agent-env 'vector)
                        "stdin" t "tty" t
                        "securityContext" (restricted-security-context)
                        "resources" resources
                        "volumeMounts" (coerce (append mounts
                                                       (and gr8 (list (obj "name" "gr8" "mountPath" "/opt/gr8"
                                                                           "readOnly" t))))
                                               'vector)))
              "volumes"
              (coerce (append (list (obj "name" "home" "persistentVolumeClaim" (obj "claimName" name)))
                              (and toolkit (list (obj "name" "toolkit" "configMap" (obj "name" toolkit))))
                              (and gr8 (list (if gr8-copied
                                                 (obj "name" "gr8" "emptyDir" (obj))
                                                 (obj "name" "gr8" "image" (obj "reference" gr8
                                                                                "pullPolicy" "IfNotPresent")))))
                              (and fenced
                                   (list (obj "name" "egress-trust"
                                              "projected" (obj "sources"
                                                               (arr (obj "clusterTrustBundle"
                                                                         (obj "name" "gr8s-egress"
                                                                              "path" "egress-ca.pem"
                                                                              "optional" t))))))))
                      'vector)))))

;;; Operations

(defun sessions-namespace () (config-namespace *config*))

(defun image-pull-secrets ()
  "What a Pod made on the cluster bound now pulls its images with, as its spec takes
them; :OMIT for nothing (multigr8-fa1)."
  (let ((names (append (config-image-pull-secrets *config*)
                       (let ((ecr (config-ecr *config*))) (and ecr (list (getf ecr :secret)))))))
    (if names (map 'vector (lambda (name) (obj "name" name)) names) :omit)))

(defun get-claim (name)
  (kube-request "GET" (ns-path (sessions-namespace) "persistentvolumeclaims" name) :not-found nil))

(defun get-pod (name)
  (kube-request "GET" (ns-path (sessions-namespace) "pods" name) :not-found nil))

(defvar *queue-due* nil
  "True when a slot may have freed (a session stopped, its Pod went) or a session
queued, so the queue looks within a second (RUN-QUEUE).")

(defun pod-made (pod)
  "Take POD, as the API answered, as the watch would: a Pod the GUI made is known at
once, not when the watch catches up, which a dead watch never does (multigr8-fx2)."
  (when pod (pod-event "ADDED" pod)))

(defun toolkit-digest (config-map)
  (hex (sha256 (to-json (obj "data" (or (jget config-map "data") (obj))
                             "binaryData" (or (jget config-map "binaryData") (obj)))))))

(defun ensure-toolkit-here ()
  "The development toolkit's ConfigMap on the cluster bound now, as the GUI's own
cluster has it: copied there when it is missing or differs (multigr8-j31.3). It
holds tools, never a credential."
  (let ((name (config-toolkit *config*)))
    (unless (or (null name) (home-bound-p))
      (let* ((path (ns-path (sessions-namespace) "configmaps" name))
             (home (with-home (kube-request "GET" (ns-path (sessions-namespace) "configmaps" name) :not-found nil)))
             (digest (and home (toolkit-digest home)))
             (here (kube-request "GET" path :not-found nil)))
        (when (and home (not (equal digest (and here (annotation here (note "toolkit-digest"))))))
          (let ((copy (obj "apiVersion" "v1" "kind" "ConfigMap"
                           "metadata" (obj "name" name "labels" (obj +label-managed+ "multigr8")
                                           "annotations" (obj (note "toolkit-digest") digest)))))
            (when (jget home "data") (setf (gethash "data" copy) (jget home "data")))
            (when (jget home "binaryData") (setf (gethash "binaryData" copy) (jget home "binaryData")))
            (when here (kube-request "DELETE" path :not-found nil))
            (kube-request "POST" (ns-path (sessions-namespace) "configmaps") :body copy)
            (log-info "cluster ~A: toolkit ~A copied from the GUI's own" (current-cluster-name) name)))))))

(defun create-pod-for (claim)
  "Make the Pod of the session CLAIM records. One that already exists is the one
the GUI meant to make, missed by its watch: it is taken as made."
  (with-session-cluster ((object-name claim))
    (let* ((name (object-name claim))
           (spec (claim-spec claim))
           (credentials (prepare-egress name spec)))
      (ensure-toolkit-here)
      (pod-made (handler-case
                    (kube-request "POST" (ns-path (sessions-namespace) "pods")
                                  :body (build-pod name spec :credentials credentials :login (session-login spec)
                                                   :refused (refused-hosts claim)))
                  (kube-error (e)
                    (if (eql (kube-error-status e) 409) (get-pod name) (error e))))))))

(defun start-due-p (spec &optional (now (get-universal-time)))
  "True unless SPEC asks to start later than NOW."
  (let ((at (and (jget spec "startAt") (parse-iso-time (jget spec "startAt")))))
    (or (null at) (<= at now))))

(defun create-session (spec &key name owner (start t) cluster)
  "Make a session from SPEC; its name. It waits in the queue when it should start
later, or when MAX-RUNNING sessions already run. Unless START, it is made stopped.
It is made on CLUSTER, else on its project's (multigr8-j31.2); OWNER, a home
object, owns it only there, as no other cluster's garbage collector can see it."
  (validate-spec spec)
  (let ((project (spec-project spec)))
    (unless (equal project (or (jget spec "project") ""))
      (setf spec (alexandria:copy-hash-table spec)
            (gethash "project" spec) (or project ""))))
  (let ((cluster (or cluster (project-cluster (jget spec "project")))))
    (with-cluster (cluster)
      (make-session-claim spec name (and (eq cluster (home-cluster)) owner) start))))

(defun make-session-claim (spec name owner start)
  "CREATE-SESSION's work, on the cluster bound now."
  (let* ((name (or name (session-name-for spec)))
         (queued (and start (or (not (start-due-p spec)) (not (room-to-run-p (jget spec "mission")))
                                (not (take-room spec)))))
         (spec (let ((copy (alexandria:copy-hash-table spec)))
                 (setf (gethash "desired" copy) (cond ((not start) "stopped") (queued "queued") (t "running")))
                 copy))
         (claim (kube-request "POST" (ns-path (sessions-namespace) "persistentvolumeclaims")
                              :body (build-claim name spec :owner owner))))
    ;; Known at once, not when the watch catches up.
    (claim-event "ADDED" claim)
    ;; Room may free before the next housekeeping: look again within a second.
    (when queued (setf *queue-due* t))
    (when (and start (not queued))
      (handler-bind ((error (lambda (e)
                              (log-warn "session ~A: ~A; removing its claim" name e)
                              ;; One that fails too is finished by housekeeping, as
                              ;; the claim says deleted once it was tried.
                              (handler-case (delete-session name)
                                (error (e) (log-warn "session ~A: removing its claim: ~A" name e))))))
        (create-pod-for claim)))
    (log-info "session ~A ~:[created~;queued~] (~A, ~A)" name queued (jget spec "agent")
              (or (jget spec "repo") "no repository"))
    name))

(defun under-cap-p (cap count)
  "True when COUNT running leaves room under CAP; no CAP, no limit."
  (or (null cap) (< count cap)))

(defun room-to-run-p (&optional mission)
  "True when one more session may run now: under MULTIGR8_MAX_RUNNING, and under
MISSION's spec.maxRunning when it has one (multigr8-str.2)."
  (and (under-cap-p (config-max-running *config*) (running-count))
       ;; Not while the subscription's 5-hour window is at its ceiling (multigr8-6lz.2).
       (not (usage-hold (mission-ceiling mission)))
       (or (null mission) (equal mission "")
           (and (not (mission-held-p mission))
                (under-cap-p (mission-max-running mission) (running-count mission))))))

(defun queue-order (claims priority)
  "CLAIMS in the order the queue starts them: the higher PRIORITY of their mission
first, then the oldest."
  (flet ((created (c) (or (annotation c (note "created")) ""))
         (rank (c) (funcall priority (annotation c (note "mission")))))
    (stable-sort (sort (copy-list claims) #'string< :key #'created) #'> :key #'rank)))

(defun start-queued (claims)
  "Start the queued sessions among CLAIMS that are due, by QUEUE-ORDER, while there
is room; one whose mission is at its cap waits for it. Returns the names started."
  (let ((queued (queue-order (remove-if-not (lambda (c) (and (equal (annotation c (note "desired")) "queued")
                                                             (start-due-p (claim-spec c))))
                                            claims)
                             #'mission-priority))
        (started '()))
    (dolist (claim queued)
      ;; Only where it fits a node of its cluster (TAKE-ROOM), multigr8-666.3.
      (with-session-cluster ((object-name claim))
        (when (and (room-to-run-p (annotation claim (note "mission"))) (take-room (claim-spec claim)))
          (set-desired (object-name claim) "running")
          (create-pod-for claim)
          (note-started (object-name claim))
          (push (object-name claim) started))))
    (nreverse started)))

(defparameter +max-tags+ 10)

(defun validate-tags (tags)
  "TAGS, a list from a browser, as short lowercase slugs without repeats; signal
BAD-REQUEST for anything else (multigr8-bl1.5)."
  (unless (and (vectorp tags) (not (stringp tags))) (bad-request "tags must be a list"))
  (let ((clean (remove-duplicates
                (map 'list (lambda (tag)
                             (let ((tag (and (stringp tag) (string-downcase (string-trim " " tag)))))
                               (unless (and tag (< 0 (length tag) 33)
                                            (every (lambda (c) (or (char<= #\a c #\z) (char<= #\0 c #\9) (char= c #\-))) tag))
                                 (bad-request "~S is not a tag: letters, digits and dashes, up to 32" tag))
                               tag))
                     tags)
                :test #'string= :from-end t)))
    (when (> (length clean) +max-tags+) (bad-request "at most ~D tags" +max-tags+))
    clean))

(defun set-session-tags (name tags)
  "Give session NAME the tags TAGS; its claim keeps them."
  (with-session-cluster (name)
    (let ((tags (validate-tags tags)))
      (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                        (obj "metadata" (obj "annotations" (obj (note "tags") (to-json (coerce tags 'vector))))))
      name)))

(defun validate-mission-name (mission)
  "MISSION, a Mission's name to move a session to, or \"\" for none; BAD-REQUEST else."
  (unless (and (stringp mission)
               (or (string= mission "")
                   (and (<= (length mission) 63)
                        (every (lambda (c) (or (char<= #\a c #\z) (char<= #\0 c #\9) (char= c #\-))) mission)
                        (char/= (char mission 0) #\-) (char/= (char mission (1- (length mission))) #\-))))
    (bad-request "~S is not a mission's name" mission))
  mission)

(defun set-session-mission (name mission)
  "Move session NAME to MISSION, or out of any for \"\": its claim's annotation and
label, and its Pod's label (multigr8-eco.3)."
  (with-session-cluster (name)
    (validate-mission-name mission)
    (let ((label (if (string= mission "") :null mission)))
      (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                        (obj "metadata" (obj "annotations" (obj (note "mission") mission)
                                             "labels" (obj +label-mission+ label))))
      (ignore-errors
       (kube-merge-patch (ns-path (sessions-namespace) "pods" name)
                         (obj "metadata" (obj "labels" (obj +label-mission+ label))))))
    name))

(defun set-desired (name desired)
  (with-session-cluster (name)
    (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                      (obj "metadata" (obj "annotations" (obj (note "desired") desired))))))

(defun delete-pod (name)
  (with-session-cluster (name)
    (kube-request "DELETE" (ns-path (sessions-namespace) "pods" name) :not-found nil
                                                                      :query '(("gracePeriodSeconds" . "5")))))

(defun start-session (name)
  "Run a stopped session again on its claim."
  (with-session-cluster (name)
    (let ((claim (or (get-claim name) (bad-request "no session ~A" name))))
      (set-desired name "running")
      (let ((pod (get-pod name)))
        (when (and pod (member (jget pod "status" "phase") '("Succeeded" "Failed") :test #'equal))
          (delete-pod name)
          (wait-for-pod-gone name))
        (unless (and pod (not (member (jget pod "status" "phase") '("Succeeded" "Failed") :test #'equal)))
          (create-pod-for claim)))
      name)))

(defun wait-for-pod-gone (name &key (seconds 60))
  (loop repeat (* 2 seconds)
        while (get-pod name)
        do (sleep 0.5)))

(defun stop-session (name)
  "Delete the session's Pod and keep its claim."
  (with-session-cluster (name)
    (unless (get-claim name) (bad-request "no session ~A" name))
    (set-desired name "stopped")
    (delete-pod name)
    (release-egress name)
    name))

(defparameter +max-input-bytes+ 4096)

(defun validate-input (text &key enter)
  "TEXT to type into a session: up to +MAX-INPUT-BYTES+ bytes, empty only with ENTER (a
nudge), no control characters but newline and tab (an escape could drive the agent's
terminal). BAD-REQUEST else."
  (unless (and (stringp text) (or enter (plusp (length text)))) (bad-request "nothing to type"))
  (when (> (length (utf8 text)) +max-input-bytes+) (bad-request "at most ~D bytes at once" +max-input-bytes+))
  (when (find-if (lambda (c) (and (< (char-code c) 32) (not (member c '(#\Newline #\Tab))))) text)
    (bad-request "control characters can't be typed from here"))
  text)

(defun send-input (name text &key enter)
  "Type TEXT into session NAME's agent window, as keys, then Enter when ENTER
(multigr8-eco.1). Run by exec with no shell between, so nothing in TEXT is a command."
  (with-session-cluster (name)
    (validate-input text :enter enter)
    (when (plusp (length text))
      (multiple-value-bind (out failure)
          (exec-run (sessions-namespace) name "agent" (append (session-tmux) (list "send-keys" "-t" "main" "-l" text)))
        (when failure (bad-request "couldn't type into ~A: ~A" name (or failure out)))))
    (when enter
      (exec-run (sessions-namespace) name "agent" (append (session-tmux) '("send-keys" "-t" "main" "Enter"))))
    name))

(defun restart-session (name)
  "Stop session NAME and start it again on its workspace."
  (with-session-cluster (name)
    (stop-session name)
    (wait-for-pod-gone name)
    (start-session name)))

(defun delete-session (name)
  "Delete the session: Pod, claim, policy and history."
  (with-session-cluster (name)
    (ignore-errors (set-desired name "deleted"))
    (delete-pod name)
    (release-egress name)
    (kube-request "DELETE" (ns-path (sessions-namespace) "persistentvolumeclaims" name) :not-found nil)
    (forget-session-history name)
    name))

;;; Recovery

(defparameter +lost-reasons+
  '("NodeLost" "NodeShutdown" "Terminated" "Evicted" "UnexpectedAdmissionError"
    "ContainerStatusUnknown" "Shutdown")
  "Why a Pod may end that its session had no say in: the GUI makes it again.")

(defparameter +node-lost-seconds+ 300
  "How long a Pod's node may be not Ready before its Pod in phase Unknown is taken for
lost, as Kubernetes waits before evicting: a node whose agent restarts, for an upgrade
say, is back within a minute or two, and its Pods with it.")

(defun node-not-ready-since (node)
  "When NODE's Ready condition last turned other than True (universal time), or NIL
while it is Ready or that isn't known."
  (let ((ready (find "Ready" (jlist node "status" "conditions")
                     :key (lambda (c) (jget c "type")) :test #'equal)))
    (and ready (not (equal (jget ready "status") "True"))
         (ignore-errors (parse-iso-time (jget ready "lastTransitionTime"))))))

(defun pod-lost-p (pod &key node (now (get-universal-time)))
  "True when POD ended because of its node, not its agent. A Pod in phase Unknown is
its node not answering: lost when NODE is :GONE, or not Ready for +NODE-LOST-SECONDS+;
with NODE NIL, unknown, it is waited for."
  (let ((phase (jget pod "status" "phase")))
    (or (and (equal phase "Unknown")
             (or (eq node :gone)
                 (let ((since (and node (node-not-ready-since node))))
                   (and since (>= (- now since) +node-lost-seconds+)))))
        (and (equal phase "Failed")
             (or (member (jget pod "status" "reason") +lost-reasons+ :test #'equal)
                 (some (lambda (status)
                         (member (jget status "state" "terminated" "reason") +lost-reasons+
                                 :test #'equal))
                       (jlist pod "status" "containerStatuses")))))))

(defun pod-node (pod)
  "POD's node: the Node, :GONE when there is none of its name, or NIL when it can't be
read. Listed by name, as the GUI may list nodes (for capacity) but not get one."
  (let ((name (jget pod "spec" "nodeName")))
    (if (null name)
        :gone
        (handler-case
            (or (first (jlist (kube-request "GET" "/api/v1/nodes"
                                            :query `(("fieldSelector" . ,(format nil "metadata.name=~A" name))))
                              "items"))
                :gone)
          (error () nil)))))

(defun reconcile-session (claim pod)
  "Make the Pod a running session's claim is missing, or one lost with its node, and
finish a delete that stopped partway, its claim marked deleted (multigr8-icl).
Returns what it did, or NIL."
  (with-session-cluster ((object-name claim))
    (unless (jget claim "metadata" "deletionTimestamp")
      (let ((desired (annotation claim (note "desired"))))
        (cond ((equal desired "deleted")
               (delete-session (object-name claim))
               :deleted)
              ((not (equal desired "running")) nil)
              ((null pod)
               (create-pod-for claim)
               :created)
              ((pod-lost-p pod :node (and (equal (jget pod "status" "phase") "Unknown")
                                          (pod-node pod)))
               (delete-pod (object-name claim))
               (wait-for-pod-gone (object-name claim))
               (create-pod-for claim)
               :replaced))))))

;;; Fork (docs/prd.md, Phase 10; multigr8-uuz.5): a new session on a copy of a
;;; session's claim, its working tree and its agent's conversation, the parent left
;;; as it is. The cluster's local-path storage can't clone a claim (gr8s refuses a
;;; dataSource), so a short Pod mounts both claims and copies one into the other;
;;; on node-local storage the new claim lands on the parent's node. The fork then
;;; starts as any session that has run before: its agent resumes the conversation.

(defun fork-spec (spec parent &key snapshot)
  "The spec of a fork of session PARENT, of SPEC: the same work, titled as a fork,
or as of SNAPSHOT for a rewind."
  (let ((copy (alexandria:copy-hash-table spec))
        (title (let ((title (jget spec "title"))) (if (plusp (length (or title ""))) title parent))))
    (setf (gethash "title" copy) (if snapshot
                                     (format nil "~A (as of ~A)" title snapshot)
                                     (format nil "~A (fork)" title))
          (gethash "startAt" copy) "")
    copy))

;;; Rewind (multigr8-uuz.6): at each finished turn a snapshot, in the session's own
;;; claim: ~/work's files, untracked ones too, as a commit under
;;; refs/multigr8/snapshots/STAMP (git shares what didn't change), and the agent's
;;; conversation beside it; the last 20. A rewind is a fork that then restores one.

(defparameter +snapshot-script+ "# Snapshot $HOME's session: ~/work's files as a commit under refs/multigr8/snapshots/$1,
# and the agent's conversation beside it; keep the last 20. Prints the stamp.
set -e
stamp=$1
dir=$HOME/.multigr8/snapshots
mkdir -p \"$dir/$stamp\"
if [ -d \"$HOME/work/.git\" ]; then
  cd \"$HOME/work\"
  # A fresh index of every file, untracked ones too, beside the real one.
  index=$(mktemp -d)/index
  GIT_INDEX_FILE=$index git add -A
  tree=$(GIT_INDEX_FILE=$index git write-tree)
  rm -rf \"$(dirname \"$index\")\"
  parent=$(git rev-parse -q --verify HEAD || true)
  commit=$(git -c user.name=multigr8 -c user.email=multigr8@localhost commit-tree \"$tree\" ${parent:+-p \"$parent\"} -m \"multigr8 snapshot $stamp\")
  git update-ref \"refs/multigr8/snapshots/$stamp\" \"$commit\"
fi
[ -d \"$HOME/.claude/projects\" ] && cp -a \"$HOME/.claude/projects\" \"$dir/$stamp/claude-projects\"
[ -d \"$HOME/.codex/sessions\" ] && cp -a \"$HOME/.codex/sessions\" \"$dir/$stamp/codex-sessions\"
# The oldest go past 20.
ls -1 \"$dir\" | sort | head -n -20 | while read old; do
  rm -rf \"$dir/$old\"
  [ -d \"$HOME/work/.git\" ] && git -C \"$HOME/work\" update-ref -d \"refs/multigr8/snapshots/$old\" || true
done
echo \"$stamp\""
  "Run in a session, as sh -c SCRIPT snapshot STAMP.")

(defparameter +restore-script+ "# Restore snapshot $1 in the home at $2: ~/work's files as they were, HEAD at the
# commit they were made on, and the agent's conversation as it was.
set -e
stamp=$1 home=$2
snap=\"refs/multigr8/snapshots/$stamp\"
if [ -d \"$home/work/.git\" ] && git -C \"$home/work\" rev-parse -q --verify \"$snap\" >/dev/null; then
  cd \"$home/work\"
  if git rev-parse -q --verify \"$snap^\" >/dev/null; then git reset -q --hard \"$snap^\"; fi
  git clean -fdq
  git checkout -q \"$snap\" -- .
  git reset -q
fi
if [ -d \"$home/.multigr8/snapshots/$stamp/claude-projects\" ]; then
  rm -rf \"$home/.claude/projects\"
  mkdir -p \"$home/.claude\"
  cp -a \"$home/.multigr8/snapshots/$stamp/claude-projects\" \"$home/.claude/projects\"
fi
if [ -d \"$home/.multigr8/snapshots/$stamp/codex-sessions\" ]; then
  rm -rf \"$home/.codex/sessions\"
  mkdir -p \"$home/.codex\"
  cp -a \"$home/.multigr8/snapshots/$stamp/codex-sessions\" \"$home/.codex/sessions\"
fi
echo \"restored $stamp\""
  "Run by a fork's copier, as sh -c SCRIPT restore STAMP HOME.")

(defparameter +snapshots-kept+ 20)

(defun snapshot-stamp-p (stamp)
  (and (stringp stamp) (= 15 (length stamp))
       (every #'digit-char-p (subseq stamp 0 8)) (char= #\- (char stamp 8))
       (every #'digit-char-p (subseq stamp 9))))

(defun add-snapshot-stamp (stamps stamp)
  "STAMPS with STAMP added, the last +SNAPSHOTS-KEPT+, oldest first."
  (let ((all (append (remove stamp stamps :test #'equal) (list stamp))))
    (last all +snapshots-kept+)))

(defun session-snapshots (name)
  "Session NAME's snapshots, oldest first, from its claim."
  (with-session-cluster (name)
    (let ((record (or (session-record name) (bad-request "no session ~A" name))))
      (remove "" (uiop:split-string (or (annotation (session-claim record) (note "snapshots")) "") :separator " ")
              :test #'string=))))

(defun take-snapshot (name)
  "Snapshot running session NAME, and note it on its claim and timeline."
  (with-session-cluster (name)
    (let ((stamp (multiple-value-bind (s mi h d mo y) (decode-universal-time (get-universal-time) 0)
                   (format nil "~4,'0D~2,'0D~2,'0D-~2,'0D~2,'0D~2,'0D" y mo d h mi s))))
      (multiple-value-bind (out failure)
          (ignore-errors (exec-run (sessions-namespace) name "agent" (list "sh" "-c" +snapshot-script+ "snapshot" stamp)))
        (when (and (null failure) out (search stamp out))
          (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                            (obj "metadata" (obj "annotations"
                                                 (obj (note "snapshots")
                                                      (format nil "~{~A~^ ~}" (add-snapshot-stamp (session-snapshots name) stamp))))))
          (let ((record (session-record name)))
            (when record (timeline-add record "snapshot" stamp)))
          stamp)))))

(defun copier-pod (fork parent &key snapshot)
  "The Pod copying PARENT's claim into FORK's, then, for a rewind, restoring
SNAPSHOT: not a session (it has no session label), restricted as a session is, the
parent's claim read-only."
  (let ((image (if (config-toolkit *config*) (config-toolkit-image *config*) (config-image *config*))))
    (obj "apiVersion" "v1" "kind" "Pod"
         "metadata" (obj "name" (format nil "~A-copy" fork)
                         "labels" (obj "app.kubernetes.io/managed-by" "multigr8" "multigr8.gr8s.io/fork-of" parent))
         "spec" (obj "restartPolicy" "Never"
                     "imagePullSecrets" (image-pull-secrets)
                     "automountServiceAccountToken" nil
                     "enableServiceLinks" nil
                     "securityContext" (obj "runAsNonRoot" t "runAsUser" 1000 "runAsGroup" 1000 "fsGroup" 1000
                                            "seccompProfile" (obj "type" "RuntimeDefault"))
                     "containers" (arr (obj "name" "copy" "image" image
                                            ;; tar, not cp -a: the new claim's root isn't ours to retime.
                                            "command" (if snapshot
                                                          (arr "sh" "-c" "(cd /from && tar cf - .) | (cd /to && tar xf - --no-overwrite-dir) && sh -c \"$0\" restore \"$1\" /to"
                                                               +restore-script+ snapshot)
                                                          (arr "sh" "-c" "(cd /from && tar cf - .) | (cd /to && tar xf - --no-overwrite-dir)"))
                                            "securityContext" (restricted-security-context)
                                            "volumeMounts" (arr (obj "name" "from" "mountPath" "/from" "readOnly" t)
                                                                (obj "name" "to" "mountPath" "/to"))))
                     "volumes" (arr (obj "name" "from" "persistentVolumeClaim" (obj "claimName" parent "readOnly" t))
                                    (obj "name" "to" "persistentVolumeClaim" (obj "claimName" fork)))))))

(defparameter +fork-copy-seconds+ 900 "How long a fork's copy may take.")

(defun fork-session (parent &key snapshot)
  "Fork session PARENT, as it is or, given SNAPSHOT, as it was then: a stopped
session on an empty claim, filled by a copier Pod, then started. Returns the fork's
name at once; it starts when the copy is done."
  (with-session-cluster (parent)
    (when snapshot
      (unless (and (snapshot-stamp-p snapshot) (member snapshot (session-snapshots parent) :test #'equal))
        (bad-request "~A has no snapshot ~A" parent snapshot)))
    (let* ((claim (or (get-claim parent) (bad-request "no session ~A" parent)))
           ;; Beside its parent, whose workspace it copies.
           (fork (create-session (fork-spec (claim-spec claim) parent :snapshot snapshot) :start nil
                                 :cluster (cluster-of parent))))
      (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" fork)
                        (obj "metadata" (obj "annotations" (obj (note "forked-from") parent))))
      (kube-request "POST" (ns-path (sessions-namespace) "pods") :body (copier-pod fork parent :snapshot snapshot))
      (audit parent (if snapshot "rewind" "fork")
             (format nil "~:[forked it~;rewound it, as of ~:*~A,~] into ~A" snapshot fork) :user "operator")
      (audit fork "fork" (format nil "copying ~A's workspace and conversation" parent))
      (spawn "fork copy"
             (lambda ()
               (let* ((copier (format nil "~A-copy" fork))
                      (phase (loop repeat (floor +fork-copy-seconds+ 2)
                                   for phase = (ignore-errors (jget (get-pod copier) "status" "phase"))
                                   until (member phase '("Succeeded" "Failed") :test #'equal)
                                   do (sleep 2)
                                   finally (return phase))))
                 (ignore-errors (delete-pod copier))
                 (if (equal phase "Succeeded")
                     (handler-case (progn (start-session fork)
                                          (audit fork "start" (format nil "started on a copy of ~A" parent)))
                       (error (e) (audit fork "fork" (format nil "copied, but could not start: ~A" e))))
                     (audit fork "fork" (format nil "the copy of ~A ~:[did not finish in time~;failed~]; it stays stopped"
                                                parent (equal phase "Failed")))))))
      fork)))
