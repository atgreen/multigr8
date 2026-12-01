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
  (address "0.0.0.0")
  (password-hash nil)
  ;; The GUI's own origin, for the WebSocket Origin check.
  (origin nil)
  ;; An ntfy topic or webhook to post notifications to.
  (notify-url nil)
  ;; Where notifications link to.
  (public-url nil))

(defvar *config* (make-config))

(defparameter +label-managed+ "app.kubernetes.io/managed-by")
(defparameter +label-session+ "multigr8.gr8s.io/session")
(defparameter +label-agent+ "multigr8.gr8s.io/agent")
(defparameter +annotation-prefix+ "multigr8.gr8s.io/")
(defparameter +selector+ (format nil "~A=multigr8" +label-managed+))

(defun note (name) (concatenate 'string +annotation-prefix+ name))

;;; Agents

(defstruct agent
  name command (resume nil) hosts (login nil) description)

(defparameter *agents*
  (list (make-agent :name "claude" :description "Claude Code"
                    :hosts '("api.anthropic.com" "platform.claude.com" "claude.ai"
                             "downloads.claude.ai" "statsig.anthropic.com")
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

(defun session-labels (name agent)
  (obj +label-managed+ "multigr8" +label-session+ name +label-agent+ agent))

(defun spec-annotations (spec)
  (obj (note "title") (or (jget spec "title") "")
       (note "repo") (or (jget spec "repo") "")
       (note "branch") (or (jget spec "branch") "")
       (note "base") (or (jget spec "base") "")
       (note "agent") (jget spec "agent")
       (note "prompt") (or (jget spec "prompt") "")
       (note "hosts") (to-json (coerce (jlist spec "hosts") 'vector))
       (note "created") (iso-time)
       (note "desired") "running"))

(defun claim-spec (claim)
  "The session spec recorded on CLAIM."
  (flet ((a (key) (or (annotation claim (note key)) "")))
    (obj "name" (object-name claim)
         "title" (a "title") "repo" (a "repo") "branch" (a "branch") "base" (a "base")
         "agent" (a "agent") "prompt" (a "prompt")
         "hosts" (or (ignore-errors (parse-json (a "hosts"))) #())
         "created" (a "created") "desired" (a "desired"))))

(defun build-claim (name spec)
  (obj "apiVersion" "v1" "kind" "PersistentVolumeClaim"
       "metadata" (obj "name" name
                       "labels" (session-labels name (jget spec "agent"))
                       "annotations" (spec-annotations spec))
       "spec" (obj "accessModes" (arr "ReadWriteOnce")
                   "storageClassName" (or (config-storage-class *config*) :omit)
                   "resources" (obj "requests" (obj "storage" (config-storage *config*))))))

(defun env-var (name value)
  (obj "name" name "value" value))

(defparameter +home+ "/home/agent")
(defparameter +tmux-socket+ "/tmp/multigr8.tmux")
(defparameter +toolkit-bin+ "/home/agent/.multigr8/toolkit/bin/")

(defun session-tmux ()
  "The tmux a session runs, as a command prefix."
  (list (if (config-toolkit *config*) (concatenate 'string +toolkit-bin+ "tmux") "tmux")
        "-S" +tmux-socket+))

(defun restricted-security-context ()
  (obj "allowPrivilegeEscalation" nil "capabilities" (obj "drop" (arr "ALL"))))

(defun build-pod (name spec &key credentials)
  "The Pod for session NAME, from its SPEC. CREDENTIALS are extra environment
variables (stand-ins, from egress.lisp)."
  (let* ((toolkit (config-toolkit *config*))
         (image (if toolkit (config-toolkit-image *config*) (config-image *config*)))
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
                                  (env-var "MULTIGR8_PROMPT" (jget spec "prompt"))
                                  (env-var "MULTIGR8_HOOK_URL" (or (config-hook-url *config*) ""))
                                  (env-var "MULTIGR8_HOOK_TOKEN" (hook-token name)))
                            credentials))
         (home-mount (obj "name" "home" "mountPath" +home+))
         (trust-mount (obj "name" "egress-trust" "mountPath" "/run/multigr8/trust" "readOnly" t))
         (mounts (append (list home-mount) (and fenced (list trust-mount))))
         (labels (session-labels name agent)))
    (when fenced
      (setf (gethash "gr8s.io/gr8-ask" labels) "true"))
    (obj "apiVersion" "v1" "kind" "Pod"
         "metadata" (obj "name" name "labels" labels
                         "annotations" (obj (note "title") (or (jget spec "title") "")))
         "spec"
         (obj "restartPolicy" "Never"
              "automountServiceAccountToken" nil
              "enableServiceLinks" nil
              "terminationGracePeriodSeconds" 10
              "securityContext" (obj "runAsNonRoot" t "runAsUser" 1000 "runAsGroup" 1000
                                     "fsGroup" 1000
                                     "seccompProfile" (obj "type" "RuntimeDefault"))
              "initContainers"
              (arr (obj "name" "clone" "image" image
                        "command" (if toolkit
                                      (arr "sh" "-c" "mkdir -p /tmp/tk && tar -C /tmp/tk -xJf /toolkit/toolkit.txz && exec /tmp/tk/bin/multigr8-clone")
                                      (arr "multigr8-clone"))
                        "env" (coerce clone-env 'vector)
                        "securityContext" (restricted-security-context)
                        "volumeMounts" (coerce (append mounts
                                                       (and toolkit (list (obj "name" "toolkit" "mountPath" "/toolkit" "readOnly" t))))
                                               'vector)))
              "containers"
              (arr (obj "name" "agent" "image" image
                        "command" (arr (if toolkit
                                           (concatenate 'string +toolkit-bin+ "multigr8-session")
                                           "multigr8-session")
                                       agent)
                        "workingDir" +home+
                        "env" (coerce agent-env 'vector)
                        "stdin" t "tty" t
                        "securityContext" (restricted-security-context)
                        "resources" (obj "requests" (obj "cpu" (config-cpu-request *config*)
                                                         "memory" (config-memory-request *config*))
                                         "limits" (obj "cpu" (config-cpu-limit *config*)
                                                       "memory" (config-memory-limit *config*)))
                        "volumeMounts" (coerce mounts 'vector)))
              "volumes"
              (coerce (append (list (obj "name" "home" "persistentVolumeClaim" (obj "claimName" name)))
                              (and toolkit (list (obj "name" "toolkit" "configMap" (obj "name" toolkit))))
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

(defun get-claim (name)
  (kube-request "GET" (ns-path (sessions-namespace) "persistentvolumeclaims" name) :not-found nil))

(defun get-pod (name)
  (kube-request "GET" (ns-path (sessions-namespace) "pods" name) :not-found nil))

(defun create-pod-for (claim)
  "Make the Pod of the session CLAIM records."
  (let* ((name (object-name claim))
         (spec (claim-spec claim))
         (credentials (prepare-egress name spec)))
    (kube-request "POST" (ns-path (sessions-namespace) "pods")
                  :body (build-pod name spec :credentials credentials))))

(defun create-session (spec)
  "Make a session from SPEC; its name."
  (validate-spec spec)
  (let* ((name (session-name-for spec))
         (claim (kube-request "POST" (ns-path (sessions-namespace) "persistentvolumeclaims")
                              :body (build-claim name spec))))
    (handler-bind ((error (lambda (e)
                            (log-warn "session ~A: ~A; removing its claim" name e)
                            (ignore-errors (delete-session name)))))
      (create-pod-for claim))
    (log-info "session ~A created (~A, ~A)" name (jget spec "agent") (or (jget spec "repo") "no repository"))
    name))

(defun set-desired (name desired)
  (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" name)
                    (obj "metadata" (obj "annotations" (obj (note "desired") desired)))))

(defun delete-pod (name)
  (kube-request "DELETE" (ns-path (sessions-namespace) "pods" name) :not-found nil
                                                                    :query '(("gracePeriodSeconds" . "5"))))

(defun start-session (name)
  "Run a stopped session again on its claim."
  (let ((claim (or (get-claim name) (bad-request "no session ~A" name))))
    (set-desired name "running")
    (let ((pod (get-pod name)))
      (when (and pod (member (jget pod "status" "phase") '("Succeeded" "Failed") :test #'equal))
        (delete-pod name)
        (wait-for-pod-gone name))
      (unless (and pod (not (member (jget pod "status" "phase") '("Succeeded" "Failed") :test #'equal)))
        (create-pod-for claim)))
    name))

(defun wait-for-pod-gone (name &key (seconds 60))
  (loop repeat (* 2 seconds)
        while (get-pod name)
        do (sleep 0.5)))

(defun stop-session (name)
  "Delete the session's Pod and keep its claim."
  (unless (get-claim name) (bad-request "no session ~A" name))
  (set-desired name "stopped")
  (delete-pod name)
  (release-egress name)
  name)

(defun delete-session (name)
  "Delete the session: Pod, claim, policy and history."
  (ignore-errors (set-desired name "deleted"))
  (delete-pod name)
  (release-egress name)
  (kube-request "DELETE" (ns-path (sessions-namespace) "persistentvolumeclaims" name) :not-found nil)
  (forget-session-history name)
  name)

;;; Recovery

(defparameter +lost-reasons+
  '("NodeLost" "NodeShutdown" "Terminated" "Evicted" "UnexpectedAdmissionError"
    "ContainerStatusUnknown" "Shutdown")
  "Why a Pod may end that its session had no say in: the GUI makes it again.")

(defun pod-lost-p (pod)
  "True when POD ended because of its node, not its agent."
  (let ((phase (jget pod "status" "phase")))
    (or (equal phase "Unknown")
        (and (equal phase "Failed")
             (or (member (jget pod "status" "reason") +lost-reasons+ :test #'equal)
                 (some (lambda (status)
                         (member (jget status "state" "terminated" "reason") +lost-reasons+
                                 :test #'equal))
                       (jlist pod "status" "containerStatuses")))))))

(defun reconcile-session (claim pod)
  "Make the Pod a running session's claim is missing, or one lost with its node.
Returns what it did, or NIL."
  (when (and (equal (annotation claim (note "desired")) "running")
             (not (jget claim "metadata" "deletionTimestamp")))
    (cond ((null pod)
           (create-pod-for claim)
           :created)
          ((pod-lost-p pod)
           (delete-pod (object-name claim))
           (wait-for-pod-gone (object-name claim))
           (create-pod-for claim)
           :replaced))))
