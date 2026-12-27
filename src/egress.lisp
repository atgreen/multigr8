;;;; Fencing a session with gr8s: hostnames, credentials and approvals.
;;;;
;;;; multigr8 enforces nothing itself, and builds no policy objects either (docs/prd.md,
;;;; Phase 7). For each running session it declares a Gr8Run, as gr8 does for a run
;;;; on a laptop: the session's hosts, and for each credential the Secret holding its
;;;; real token. gr8s turns that into the ClusterNetworkPolicy, SecurityProfile and
;;;; credential Secrets for the session's Pod alone, mints each credential's stand-in
;;;; and publishes it in the Gr8Run's status, and the Pod's environment holds only
;;;; those. Anything else stops at the namespace's own NetworkPolicy, which the
;;;; install makes and which isolates every session Pod's egress.
;;;;
;;;; The real tokens come from one Secret in the GUI's own namespace, which the
;;;; GUI may read; it can create Secrets where the agents run but never read them.

(in-package #:multigr8)

(defparameter +gr8run-group+ "gr8.gr8s.io")
(defparameter +gr8run-version+ "v1alpha1")
(defparameter +stand-in-seconds+ 60
  "How long a session's start waits for gr8s to publish its stand-ins: a busy leader,
just after an upgrade, took 10 s.")

(defvar *credentials-source* nil
  "Where the real tokens are: (namespace . secret-name), or NIL for none.")

;;; Credential kinds

(defstruct credential-kind
  key          ; the key in the credentials Secret
  env          ; the variable the session's stand-in goes in
  hosts header template prefix agents)

(defparameter *credential-kinds*
  (list (make-credential-kind :key "claude-oauth-token" :env "CLAUDE_CODE_OAUTH_TOKEN"
                              :hosts '("api.anthropic.com") :header "authorization"
                              :template "Bearer {{ .Token }}" :prefix ""
                              :agents '("claude")))
  "Model-provider credentials: subscriptions only, never an API key (multigr8-qkz).
A git token is keyed git-HOST; see GIT-CREDENTIAL.")

(defparameter +refused-credential-keys+ '("anthropic-api-key" "openai-api-key")
  "API keys a credentials Secret may still hold from before: sessions get none of them.")

(defvar *warned-refused-credentials* '())

(defvar *ssh-hosts-cache* nil
  "Each SSH server (ssh.lisp), without its key, (:host :projects), and when they were
read; what changes them clears it.")

(defun warn-refused-credentials (tokens)
  "Say once for each API key in TOKENS that sessions won't get it; the keys newly said."
  (loop for key in +refused-credential-keys+
        when (and (gethash key tokens) (not (member key *warned-refused-credentials* :test #'string=)))
          do (push key *warned-refused-credentials*)
             (log-warn "the credentials Secret holds ~A: multigr8 uses subscriptions only, so sessions get no stand-in for it" key)
          and collect key))

(defun read-credentials ()
  "The credentials Secret's entries, as a hash table of key to token string."
  (with-home
    (let ((table (make-hash-table :test 'equal)))
      (when *credentials-source*
        (when-let (secret (kube-request "GET" (ns-path (car *credentials-source*) "secrets"
                                                       (cdr *credentials-source*))
                                        :not-found nil))
          (when-let (data (jget secret "data"))
            (maphash (lambda (key value)
                       (setf (gethash key table)
                             (string-trim '(#\Newline #\Space #\Return)
                                          (from-utf8 (base64-decode value)))))
                     data))))
      table)))

;;; Setting credentials (multigr8-k2a): the operator writes a token once, from the
;;; browser; it goes into the credentials Secret and never comes back out. Sessions get
;;; stand-ins for it as for any credential there.

(defun credential-kind (key)
  "What credential KEY of the credentials Secret is, (:label :hosts), or NIL for a key
the GUI doesn't set."
  (cond ((equal key "claude-oauth-token")
         (list :label "Claude subscription token (claude setup-token)" :hosts '("api.anthropic.com")))
        ((and (starts-with-p "git-" key) (valid-hostname-p (subseq key 4)))
         (let ((host (subseq key 4)))
           (list :label (if (equal host "github.com") "GitHub" (format nil "git on ~A" host))
                 :hosts (if (equal host "github.com") '("github.com" "api.github.com") (list host)))))
        ;; ACCESS:SECRET the GUI makes another cluster's buckets and keys with
        ;; (multigr8-7g0); never a session's.
        ((and (starts-with-p "s3-admin-" key) (cluster-name-p (subseq key 9)))
         (list :label (format nil "S3 admin key for cluster ~A (ACCESS:SECRET)" (subseq key 9))
               :hosts '()))
        ;; ACCESS_KEY_ID:SECRET_ACCESS_KEY the GUI asks a cluster's ECR for pull
        ;; tokens with; never a session's (multigr8-fa1).
        ((and (starts-with-p "ecr-" key) (cluster-name-p (subseq key 4)))
         (list :label (format nil "AWS key for cluster ~A's ECR pulls (ACCESS_KEY_ID:SECRET)" (subseq key 4))
               :hosts '()))
        ;; A private key gr8s's bastion logs in to the server with; set with
        ;; SET-SSH-SERVER, which keeps its known_hosts and scope beside it.
        ((and (starts-with-p "ssh-" key) (ssh-host-p (subseq key 4)))
         (list :label (format nil "SSH to ~A" (subseq key 4)) :hosts (list (subseq key 4)) :ssh t))
        ;; USER:PASSWORD multigr8-build pushes with (multigr8-9ko).
        ((and (starts-with-p "registry-" key) (valid-hostname-p (subseq key 9)))
         (list :label (format nil "image registry ~A (USER:PASSWORD)" (subseq key 9))
               :hosts (list (subseq key 9))))))

(defun credential-patch (key token now)
  "The merge patch setting credential KEY to TOKEN in the credentials Secret, noting NOW."
  (unless (credential-kind key) (bad-request "~S is not a credential multigr8 sets" key))
  (when (getf (credential-kind key) :ssh)
    (bad-request "an SSH server is set with its known_hosts, at /api/ssh/HOST"))
  (unless (and (stringp token) (< 0 (length token) 8192)
               (every (lambda (c) (and (graphic-char-p c) (char/= c #\Space))) token))
    (bad-request "a token is one word of printable characters"))
  (obj "metadata" (obj "annotations" (obj (note (format nil "set-~A" key)) now))
       "data" (obj key (base64-encode (utf8 token)))))

(defun credentials-from-secret (secret)
  "What the credentials SECRET holds, for the browser: each key, what it is, when it was
set, and whether sessions ignore it; never a value."
  (let ((data (or (jget secret "data") (obj)))
        (annotations (or (jget secret "metadata" "annotations") (obj))))
    (coerce (sort (loop for key being the hash-keys of data
                        for kind = (credential-kind key)
                        for ssh = (and (getf kind :ssh) (parse-ssh-settings (gethash (note key) annotations)))
                        collect (obj "key" key
                                     "label" (if kind (getf kind :label) key)
                                     ;; What isn't secret about an SSH server, to edit.
                                     "ssh" (if ssh
                                               (obj "host" (subseq key 4)
                                                    "knownHosts" (getf ssh :known-hosts)
                                                    "user" (or (getf ssh :user) :null)
                                                    "port" (getf ssh :port)
                                                    "projects" (if (getf ssh :projects)
                                                                   (coerce (getf ssh :projects) 'vector)
                                                                   :null))
                                               :omit)
                                     "hosts" (coerce (getf kind :hosts) 'vector)
                                     "setAt" (or (gethash (note (format nil "set-~A" key)) annotations) :null)
                                     "ignored" (and (member key +refused-credential-keys+ :test #'string=) t)))
                  #'string< :key (lambda (c) (jget c "key")))
            'vector)))

(defun credentials-path ()
  (and *credentials-source* (ns-path (car *credentials-source*) "secrets" (cdr *credentials-source*))))

(defun credentials-json ()
  (with-home
    (let ((secret (and (credentials-path) (kube-request "GET" (credentials-path) :not-found nil))))
      (obj "secret" (if *credentials-source*
                        (format nil "~A/~A" (car *credentials-source*) (cdr *credentials-source*))
                        :null)
           "brokered" (eq (config-egress *config*) :gr8s)
           "credentials" (if secret (credentials-from-secret secret) #())))))

(defun patch-credentials-secret (patch)
  "Apply the merge PATCH to the credentials Secret, making it if it isn't there."
  (handler-case (kube-merge-patch (credentials-path) patch)
    (kube-error (e)
      (unless (eql 404 (kube-error-status e)) (error e))
      (kube-request "POST" (ns-path (car *credentials-source*) "secrets")
                    :body (obj "apiVersion" "v1" "kind" "Secret" "type" "Opaque"
                               "metadata" (obj "name" (cdr *credentials-source*)
                                               "labels" (obj +label-managed+ "multigr8")
                                               "annotations" (jget patch "metadata" "annotations"))
                               "data" (jget patch "data"))))))

(defun set-credential (key token)
  "Write TOKEN as credential KEY, making the credentials Secret if it isn't there."
  (with-home
    (unless (credentials-path) (bad-request "no credentials Secret: set MULTIGR8_CREDENTIALS"))
    (patch-credentials-secret (credential-patch key token (iso-time)))
    (log-info "credential ~A set from the browser" key)
    (obj "key" key "set" t)))

(defun remove-credential (key)
  (with-home
    (unless (credential-kind key) (bad-request "~S is not a credential multigr8 sets" key))
    (unless (credentials-path) (bad-request "no credentials Secret: set MULTIGR8_CREDENTIALS"))
    (kube-merge-patch (credentials-path)
                      ;; And what goes with it, for an SSH server.
                      (obj "metadata" (obj "annotations" (obj (note (format nil "set-~A" key)) :null
                                                              (note key) :null))
                           "data" (obj key :null)))
    (setf *ssh-hosts-cache* nil)
    (log-info "credential ~A removed from the browser" key)
    (obj "key" key "set" nil)))

(defun github-repo-path (repo)
  "OWNER/REPO of a github.com URL, or NIL."
  (when (equal (repo-host repo) "github.com")
    (let* ((path (string-trim "/" (nth-value 3 (parse-url repo))))
           (path (if (alexandria:ends-with-subseq ".git" path) (subseq path 0 (- (length path) 4)) path))
           (parts (split-sequence:split-sequence #\/ path)))
      (and (= 2 (length parts)) (every #'plusp (mapcar #'length parts))
           (format nil "~A/~A" (first parts) (second parts))))))

(defun git-credential-rule-paths (repo)
  "Where a session's git token may go: its own repository, on GitHub, over git and
the REST API, and GraphQL, which gh pr and gh issue use. GraphQL names its
repositories in the body, so there the token's own scope is the fence: a
fine-grained token keeps a session to the repositories it names. NIL elsewhere,
for the whole host."
  (when-let (path (github-repo-path repo))
    (list (format nil "/~A.git/" path) (format nil "/~A/" path)
          (format nil "/repos/~A/" path) (format nil "=/repos/~A" path) "=/graphql")))

(defun session-credentials (spec)
  "The credentials SPEC's session gets: a list of plists (:key :env :token :hosts
:header :template :prefix :paths :read-paths)."
  (let* ((tokens (read-credentials))
         (agent (jget spec "agent"))
         (repo (or (jget spec "repo") ""))
         ;; A stored login stands in for the agent's own credential (multigr8-dfw).
         (login (session-login spec)))
    (warn-refused-credentials tokens)
    (append
     (and login (list (list :login agent)))
     (loop for kind in *credential-kinds*
           for token = (gethash (credential-kind-key kind) tokens)
           when (and token (plusp (length token)) (not login)
                     (member agent (credential-kind-agents kind) :test #'equal))
             collect (list :key (credential-kind-key kind) :env (credential-kind-env kind)
                           :token token :hosts (credential-kind-hosts kind)
                           :header (credential-kind-header kind)
                           :template (credential-kind-template kind)
                           :prefix (credential-kind-prefix kind)))
     (let* ((host (repo-host repo))
            (token (and host (gethash (format nil "git-~A" host) tokens))))
       (when (and token (plusp (length token)))
         (list (list :key (format nil "git-~A" host) :env "GIT_TOKEN" :token token
                     :hosts (if (equal host "github.com") '("github.com" "api.github.com") (list host))
                     :header "authorization" :template "Bearer {{ .Token }}" :prefix ""
                     :paths (git-credential-rule-paths repo)
                     ;; Reading the account, as gh auth status does, but never changing it.
                     :read-paths (and (equal host "github.com") '("=/user"))))))
     ;; The servers it may log in to, for every session or its project's.
     (ssh-credentials (read-ssh-servers) spec))))

;;; Objects

(defun session-hosts (spec &optional approved)
  "Every host SPEC's session may reach."
  (let ((agent (find-agent (jget spec "agent")))
        (repo-host (repo-host (or (jget spec "repo") ""))))
    (remove-duplicates
     (append (and agent (agent-hosts agent))
             (and repo-host (list repo-host))
             (and (equal repo-host "github.com") '("api.github.com" "codeload.github.com"))
             (jlist spec "hosts")
             ;; The SSH servers it may log in to.
             (session-ssh-hosts spec)
             ;; Its project's bucket (multigr8-kdw.12).
             (and (plusp (length (or (jget spec "project") ""))) (s3-session-host)
                  (list (s3-session-host)))
             (global-hosts)
             approved)
     :test #'string-equal :from-end t)))

(defun credential-secret-name (session key) (format nil "~A-~A" session key))

(defun owner-reference (claim)
  (obj "apiVersion" "v1" "kind" "PersistentVolumeClaim" "name" (object-name claim)
       "uid" (jget claim "metadata" "uid") "blockOwnerDeletion" nil))

(defun credential-secret (session credential claim)
  "The Secret holding CREDENTIAL's real token, for SESSION's Gr8Run to name."
  (obj "apiVersion" "v1" "kind" "Secret" "type" "Opaque"
       "metadata" (obj "name" (credential-secret-name session (getf credential :key))
                       "labels" (obj +label-managed+ "multigr8" +label-session+ session)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "stringData" (if (equal (getf credential :kind) "sshKey")
                        (obj "ssh-privatekey" (getf credential :token)
                             "known_hosts" (getf credential :known-hosts))
                        (obj "token" (getf credential :token)))))

(defun gr8run-credential (session credential)
  "CREDENTIAL as a Gr8Run's policy has it: a stored login by its Secret, whose hosts and
refresh are the login's; a token with where it goes and how, and the Secret holding it."
  (when (getf credential :login)
    (return-from gr8run-credential
      (obj "login" (getf credential :login)
           "secretRef" (obj "name" (login-secret-name (getf credential :login))))))
  ;; gr8s's bastion logs in with the key once the server's key is a known one.
  (when (equal (getf credential :kind) "sshKey")
    (return-from gr8run-credential
      (let ((name (credential-secret-name session (getf credential :key))))
        (obj "kind" "sshKey"
             "secretRef" (obj "name" name "key" "ssh-privatekey")
             "knownHostsSecretRef" (obj "name" name "key" "known_hosts")
             "hosts" (coerce (getf credential :hosts) 'vector)
             "user" (or (getf credential :user) :omit)
             "ports" (coerce (getf credential :ports) 'vector)))))
  (obj "secretRef" (obj "name" (credential-secret-name session (getf credential :key)) "key" "token")
       "hosts" (coerce (getf credential :hosts) 'vector)
       "env" (getf credential :env)
       "prefix" (getf credential :prefix)
       "header" (getf credential :header)
       "template" (getf credential :template)
       "paths" (if (getf credential :paths) (coerce (getf credential :paths) 'vector) :omit)
       "readPaths" (if (getf credential :read-paths) (coerce (getf credential :read-paths) 'vector) :omit)))

(defun session-gr8run (session spec hosts credentials claim)
  "SESSION's Gr8Run: its Pod, its agent, the HOSTS it may reach and its CREDENTIALS.
It goes with the session's CLAIM."
  (obj "apiVersion" (format nil "~A/~A" +gr8run-group+ +gr8run-version+)
       "kind" "Gr8Run"
       "metadata" (obj "name" session
                       "labels" (obj +label-managed+ "multigr8" +label-session+ session)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "spec" (obj "pod" session
                   "command" (label-value (jget spec "agent"))
                   ;; Its project's namespace, as its ServiceAccount (multigr8-kdw.2).
                   "cluster" (let ((project (jget spec "project")))
                               (if (plusp (length (or project "")))
                                   (obj "namespace" (project-namespace project) "serviceAccount" "agent")
                                   :omit))
                   "policy" (obj "hosts" (coerce hosts 'vector)
                                 "credentials" (if credentials
                                                   (coerce (mapcar (lambda (c) (gr8run-credential session c))
                                                                   credentials)
                                                           'vector)
                                                   :omit)))))

(defun gr8run-stand-in-env (run)
  "The environment variables RUN's Pod gets, from the stand-ins gr8s published in its
status, and whether they are all there (with none asked for, they are)."
  ;; Only a token has a stand-in: a key's sandbox holds nothing.
  (let* ((wanted (count-if-not (lambda (c) (jget c "kind"))
                               (or (jget run "spec" "policy" "credentials") #())))
         (published (coerce (or (jget run "status" "credentials") #()) 'list))
         (env (loop for credential in (sort (copy-list published) #'< :key (lambda (c) (jget c "index")))
                    for name = (jget credential "env")
                    for stand-in = (jget credential "standIn")
                    when (and name stand-in)
                      collect (env-var name stand-in)
                      and when (equal name "GIT_TOKEN")
                            collect (env-var "GH_TOKEN" stand-in))))
    (if (>= (length published) wanted)
        (values env t)
        (values nil nil))))

(defun approved-hosts (claim)
  (and claim (coerce (or (ignore-errors (parse-json (annotation claim (note "approved")))) #()) 'list)))

(defun host-matches-p (pattern host)
  "True when HOST is PATTERN, or PATTERN is *.example.com and HOST is a name under
example.com (not example.com itself): what gr8s allows for a domainNames entry."
  (let ((pattern (string-downcase (string-right-trim "." pattern)))
        (host (string-downcase (string-right-trim "." host))))
    (if (starts-with-p "*." pattern)
        (let ((suffix (subseq pattern 1)))
          (and (> (length host) (length suffix)) (alexandria:ends-with-subseq suffix host)))
        (string= pattern host))))

(defun refused-hosts (claim)
  "The hosts refused to CLAIM's session, kept on the claim so a later Pod is
labelled with them too, and a replayed request isn't asked about again."
  (and claim (coerce (or (ignore-errors (parse-json (annotation claim (note "refused")))) #()) 'list)))

(defun gr8run-path (&optional name)
  (group-path +gr8run-group+ +gr8run-version+ (sessions-namespace) "gr8runs" name))

(defun live-refusals (run written)
  "RUN's refusals, but those for want of a Secret named in WRITTEN, which this start
has written since gr8s looked."
  (remove-if (lambda (refusal)
               (some (lambda (name) (search (format nil "Secret ~A is not in namespace" name) refusal))
                     written))
             (jlist run "status" "refused")))

(defun wait-for-stand-ins (session &optional written)
  "The stand-in environment of SESSION's Gr8Run, once gr8s has published it. WRITTEN
names the credential Secrets this start has written."
  (with-session-cluster (session)
    (let ((deadline (+ (get-internal-real-time) (* +stand-in-seconds+ internal-time-units-per-second)))
          (run nil))
      (loop
        (setf run (kube-request "GET" (gr8run-path session) :not-found nil))
        ;; Refused, it won't be published, or not all of it: say why now, not after the
        ;; wait. A refusal for want of a Secret this start has written is gr8s's from
        ;; before it: wait for it to look again.
        (when (live-refusals run written)
          (error "gr8s refused ~A's Gr8Run: ~{~A~^; ~}" session (live-refusals run written)))
        (multiple-value-bind (env ready) (and run (gr8run-stand-in-env run))
          (when (and ready (null (jlist run "status" "refused"))) (return env)))
        (when (> (get-internal-real-time) deadline)
          (error "gr8s published no stand-ins for ~A in ~D s~@[: ~{~A~^; ~}~]" session +stand-in-seconds+
                 (and run (coerce (or (jget run "status" "refused") #()) 'list))))
        (sleep 0.25)))))

(defun prepare-egress (session spec)
  "Declare SESSION's Gr8Run, with its credentials' Secrets, before its Pod starts;
the environment variables that carry its stand-ins (and how git finds them)."
  (with-session-cluster (session)
    (when (eq (config-egress *config*) :gr8s)
      (let* ((claim (get-claim session))
             (hosts (session-hosts spec (approved-hosts claim)))
             (credentials (session-credentials spec)))
        ;; Written in place, never removed first: gr8s reads them as it reconciles the
        ;; Gr8Run, and one gone for a moment refused the run (multigr8 restart race).
        ;; A stored login's Secret is the namespace's, shared; a token's is the session's.
        (let ((secrets (loop for credential in credentials
                             unless (getf credential :login)
                               collect (credential-secret session credential claim))))
          (dolist (secret secrets) (put-credential-secret secret))
          (release-credentials session :keep (mapcar #'object-name secrets))
          (let ((run (session-gr8run session spec hosts credentials claim)))
            ;; Changed at each start, so gr8s looks at it again, with the Secrets there.
            (setf (jget run "metadata" "annotations") (obj (note "started") (iso-time)))
            (kube-apply (gr8run-path session) run))
          (append (wait-for-stand-ins session (mapcar #'object-name secrets))
                  (ssh-servers-env credentials)))))))

(defun put-credential-secret (secret)
  "Make SECRET, or bring the one of its name to it."
  (handler-case (kube-request "POST" (ns-path (sessions-namespace) "secrets") :body secret)
    (kube-error (e)
      (unless (eql 409 (kube-error-status e)) (error e))
      (kube-merge-patch (ns-path (sessions-namespace) "secrets" (object-name secret))
                        (obj "metadata" (obj "labels" (jget secret "metadata" "labels")
                                             "ownerReferences" (or (jget secret "metadata" "ownerReferences") :null))
                             ;; As data, which a merge patch sets key by key.
                             "data" (let ((data (obj)))
                                      (maphash (lambda (key value) (setf (gethash key data) (base64-encode (utf8 value))))
                                               (jget secret "stringData"))
                                      data))))))

(defun stale-credential-secrets (secrets keep)
  "The names among SECRETS, a Secret list's items, that aren't in KEEP."
  (loop for secret in secrets
        for name = (object-name secret)
        unless (member name keep :test #'string=) collect name))

(defun release-credentials (session &key keep)
  "Delete SESSION's credential Secrets but those named in KEEP."
  (with-session-cluster (session)
    (ignore-errors
     (let ((selector (format nil "~A,~A=~A" +selector+ +label-session+ session)))
       (if (null keep)
           (kube-request "DELETE" (ns-path (sessions-namespace) "secrets") :query `(("labelSelector" . ,selector)))
           (dolist (name (stale-credential-secrets
                          (jlist (kube-request "GET" (ns-path (sessions-namespace) "secrets")
                                               :query `(("labelSelector" . ,selector)))
                                 "items")
                          keep))
             (kube-request "DELETE" (ns-path (sessions-namespace) "secrets" name) :not-found nil)))))))

(defun release-egress (session)
  "Remove SESSION's Gr8Run, so gr8s takes what it built, and its credentials, as its Pod goes."
  (with-session-cluster (session)
    (when (eq (config-egress *config*) :gr8s)
      (ignore-errors (kube-request "DELETE" (gr8run-path session) :not-found nil))
      (release-credentials session))))

;;; Approvals
;;;
;;; A session Pod is labelled gr8s.io/gr8-ask, so the node holds a connection
;;; to a host its policy refuses for up to 60 seconds and reports a PENDING flow.
;;; Allowing adds the host to the session's Gr8Run (and records it on the claim,
;;; so a later Pod gets it too); refusing labels the Pod, as gr8 does.

(defun refuse-label (host)
  (format nil "gr8s.io/refuse-~A" (subseq (hex (sha256 (string-downcase host))) 0 16)))

(defun allow-host (session host)
  (with-session-cluster (session)
    (let* ((claim (or (get-claim session) (bad-request "no session ~A" session)))
           (approved (remove-duplicates (append (approved-hosts claim) (list (string-downcase host)))
                                        :test #'string=)))
      (unless (valid-hostname-p host) (bad-request "~S is not a hostname" host))
      (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" session)
                        (obj "metadata" (obj "annotations" (obj (note "approved")
                                                                (to-json (coerce approved 'vector))
                                                                (note "refused")
                                                                (to-json (coerce (remove host (refused-hosts claim)
                                                                                         :test #'string-equal)
                                                                                 'vector))))))
      (apply-session-hosts session (claim-spec claim) approved host)
      approved)))

(defun apply-session-hosts (session spec approved &optional new-host)
  "Put the hosts SESSION may reach, from SPEC and APPROVED, in its Gr8Run; and
NEW-HOST in its builds', which wait on the same answer (multigr8-9ko)."
  (with-session-cluster (session)
    (when (eq (config-egress *config*) :gr8s)
      (kube-request "PATCH" (gr8run-path session) :not-found nil
                    :content-type "application/merge-patch+json"
                    :body (obj "spec" (obj "policy" (obj "hosts" (coerce (session-hosts spec approved) 'vector)))))
      (when new-host
        (dolist (run (session-build-runs session))
          (ignore-errors
           (kube-merge-patch (gr8run-path (object-name run))
                             (obj "spec" (obj "policy" (obj "hosts" (coerce (remove-duplicates
                                                                             (append (coerce (or (jget run "spec" "policy" "hosts") #()) 'list)
                                                                                     (list (string-downcase new-host)))
                                                                             :test #'string-equal :from-end t)
                                                                            'vector)))))))))))

(defun session-build-runs (session)
  "The Gr8Runs of SESSION's builds."
  (with-session-cluster (session)
    (jlist (ignore-errors
            (kube-request "GET" (gr8run-path) :not-found nil
                          :query `(("labelSelector" . ,(format nil "~A=~A" +label-build-of+ session)))))
           "items")))

(defun refuse-host (session host)
  (with-session-cluster (session)
    (when (starts-with-p "*." host)
      (bad-request "refuse ~A host by host: a refusal names one host" host))
    (when-let (claim (get-claim session))
      (unless (member host (refused-hosts claim) :test #'string-equal)
        (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" session)
                          (obj "metadata" (obj "annotations"
                                               (obj (note "refused")
                                                    (to-json (coerce (append (refused-hosts claim)
                                                                             (list (string-downcase host)))
                                                                     'vector))))))))
    (when (get-pod session)
      (kube-merge-patch (ns-path (sessions-namespace) "pods" session)
                        (obj "metadata" (obj "labels" (obj (refuse-label host) "true")))))
    (when (eq (config-egress *config*) :gr8s)
      (dolist (run (session-build-runs session))
        (ignore-errors
         (kube-merge-patch (ns-path (sessions-namespace) "pods" (object-name run))
                           (obj "metadata" (obj "labels" (obj (refuse-label host) "true")))))))))

(defun flow-host (flow)
  (or (jget flow "l7" "host") (jget flow "peerName")))

(defun pending-flow-p (flow)
  (and (equal (jget flow "verdict") "PENDING") (flow-host flow)))

(defun flows-path ()
  (format nil "/apis/gr8s.io/v1/namespaces/~A/flows" (sessions-namespace)))

;;; Hosts every session may reach (multigr8-1aj): the ConfigMap multigr8-hosts, one
;;; name a line, set from the GUI's approval cards and Settings, or with kubectl.
;;; A change reaches running sessions' Gr8Runs at once.

(defparameter +hosts-config-map+ "multigr8-hosts")

(defun hosts-path () (ns-path (sessions-namespace) "configmaps" +hosts-config-map+))

(defvar *global-hosts-cache* nil "The hosts every session may reach, and when they were read.")

(defun parse-host-lines (text)
  "The hostnames in TEXT, one a line; blank lines and # comments are skipped."
  (loop for line in (uiop:split-string (or text "") :separator '(#\Newline))
        for host = (string-downcase (string-trim '(#\Space #\Tab #\Return) (subseq line 0 (position #\# line))))
        when (plusp (length host)) collect host))

(defun global-hosts (&key fresh)
  "The hosts every session may reach, read at most every 30 s unless FRESH."
  (with-home
    (let ((cached *global-hosts-cache*))
      (if (and cached (not fresh) (< (- (get-universal-time) (cdr cached)) 30))
          (car cached)
          (let ((hosts (parse-host-lines
                        (ignore-errors
                         (handler-case (jget (kube-request "GET" (hosts-path)) "data" "allowed")
                           (kube-error (e) (if (eql 404 (kube-error-status e)) nil (error e))))))))
            (setf *global-hosts-cache* (cons hosts (get-universal-time)))
            hosts)))))

(defun set-global-hosts (hosts)
  "Make HOSTS the ones every session may reach (SET-HOSTS-EVERYWHERE also tells the
running sessions)."
  (with-home
    (let* ((hosts (remove-duplicates (mapcar #'string-downcase hosts) :test #'string= :from-end t))
           (data (obj "allowed" (format nil "~{~A~%~}" hosts))))
      (dolist (host hosts)
        (unless (valid-hostname-p host) (bad-request "~S is not a hostname" host)))
      (handler-case (kube-merge-patch (hosts-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +hosts-config-map+
                                                   "labels" (obj +label-managed+ "multigr8"))
                                   "data" data))))
      (setf *global-hosts-cache* (cons hosts (get-universal-time)))
      hosts)))
