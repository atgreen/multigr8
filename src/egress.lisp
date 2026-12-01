;;;; Fencing a session with gr8s: hostnames, credentials and approvals.
;;;;
;;;; multigr8 enforces nothing itself. For each running session it writes:
;;;;
;;;; - a ClusterNetworkPolicy, Admin tier, accepting the session's hosts for its
;;;;   Pod alone. Anything else stops at the namespace's own NetworkPolicy, which
;;;;   the install makes and which isolates every session Pod's egress (a Pod
;;;;   that is not a gr8 sandbox is otherwise allowed by default).
;;;; - for each credential the session gets, a Secret holding the real token with
;;;;   a fresh stand-in (gr8s.io/stand-in), and one SecurityProfile binding them
;;;;   to the session's Pod. The Pod's environment holds only the stand-ins.
;;;;
;;;; The real tokens come from one Secret in the GUI's own namespace, which the
;;;; GUI may read; it can create Secrets where the agents run but never read them.

(in-package #:multigr8)

(defparameter +cnp-group+ "policy.networking.k8s.io")
(defparameter +cnp-version+ "v1alpha2")
(defparameter +security-profile-group+ "agents.kruise.io")
(defparameter +security-profile-version+ "v1alpha1")
(defparameter +cnp-priority+ 20
  "Admin priority of session policies: above the 10 gr8 holds a user to, so an
administrator's lower-numbered rules still decide first.")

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
                              :template "Bearer {{ .Token }}" :prefix "sk-ant-oat01-"
                              :agents '("claude"))
        (make-credential-kind :key "anthropic-api-key" :env "ANTHROPIC_API_KEY"
                              :hosts '("api.anthropic.com") :header "x-api-key"
                              :template "{{ .Token }}" :prefix "sk-ant-api03-"
                              :agents '("claude"))
        (make-credential-kind :key "openai-api-key" :env "OPENAI_API_KEY"
                              :hosts '("api.openai.com") :header "authorization"
                              :template "Bearer {{ .Token }}" :prefix "sk-"
                              :agents '("codex")))
  "Model-provider credentials. A git token is keyed git-HOST; see GIT-CREDENTIAL.")

(defun new-stand-in (&optional (prefix ""))
  "A stand-in in the shape gr8s swaps: PREFIX, gr8_, 32 hex digits."
  (format nil "~Agr8_~A" prefix (hex (random-bytes 16))))

(defun read-credentials ()
  "The credentials Secret's entries, as a hash table of key to token string."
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
    table))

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
the API; NIL elsewhere, for the whole host."
  (when-let (path (github-repo-path repo))
    (list (format nil "/~A.git/" path) (format nil "/~A/" path)
          (format nil "/repos/~A/" path) (format nil "=/repos/~A" path))))

(defun session-credentials (spec)
  "The credentials SPEC's session gets: a list of plists (:key :env :token :hosts
:header :template :prefix :paths)."
  (let ((tokens (read-credentials))
        (agent (jget spec "agent"))
        (repo (or (jget spec "repo") "")))
    (append
     (loop for kind in *credential-kinds*
           for token = (gethash (credential-kind-key kind) tokens)
           when (and token (plusp (length token)) (member agent (credential-kind-agents kind) :test #'equal))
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
                     :paths (git-credential-rule-paths repo))))))))

;;; Objects

(defun policy-name (session) (format nil "multigr8-~A" session))

(defun session-hosts (spec &optional approved)
  "Every host SPEC's session may reach."
  (let ((agent (find-agent (jget spec "agent")))
        (repo-host (repo-host (or (jget spec "repo") ""))))
    (remove-duplicates
     (append (and agent (agent-hosts agent))
             (and repo-host (list repo-host))
             (and (equal repo-host "github.com") '("api.github.com" "codeload.github.com"))
             (jlist spec "hosts")
             approved)
     :test #'string-equal :from-end t)))

(defun session-network-policy (session hosts)
  (obj "apiVersion" (format nil "~A/~A" +cnp-group+ +cnp-version+)
       "kind" "ClusterNetworkPolicy"
       "metadata" (obj "name" (policy-name session)
                       "labels" (obj +label-managed+ "multigr8" +label-session+ session))
       "spec" (obj "tier" "Admin" "priority" +cnp-priority+
                   "subject" (obj "pods" (obj "namespaceSelector"
                                              (obj "matchLabels" (obj "kubernetes.io/metadata.name"
                                                                      (sessions-namespace)))
                                              "podSelector"
                                              (obj "matchLabels" (obj +label-session+ session))))
                   "egress" (if hosts
                                (arr (obj "name" "multigr8-allow" "action" "Accept"
                                          "to" (arr (obj "domainNames" (coerce hosts 'vector)))))
                                #()))))

(defun credential-secret-name (session key) (format nil "~A-~A" session key))

(defun owner-reference (claim)
  (obj "apiVersion" "v1" "kind" "PersistentVolumeClaim" "name" (object-name claim)
       "uid" (jget claim "metadata" "uid") "blockOwnerDeletion" nil))

(defun credential-secret (session credential stand-in claim)
  (obj "apiVersion" "v1" "kind" "Secret" "type" "Opaque"
       "metadata" (obj "name" (credential-secret-name session (getf credential :key))
                       "labels" (obj +label-managed+ "multigr8" +label-session+ session)
                       "annotations" (obj "gr8s.io/stand-in" stand-in)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "stringData" (obj "token" (getf credential :token))))

(defun credential-rule (session credential)
  (let ((match (obj "domains" (coerce (getf credential :hosts) 'vector)
                    "schemes" (arr "https"))))
    (when-let (paths (getf credential :paths))
      (setf (gethash "paths" match)
            (coerce (loop for path in paths
                          collect (if (starts-with-p "=" path)
                                      (obj "type" "Exact" "value" (subseq path 1))
                                      (obj "type" "Prefix" "value" path)))
                    'vector)))
    (obj "name" (getf credential :key)
         "match" (arr match)
         "actions" (obj "tokenTransformation"
                        (obj "type" "ApiKey" "failStrategy" "Block"
                             "credentialRef" (obj "secret" (obj "name" (credential-secret-name session (getf credential :key))
                                                                "key" "token"))
                             "apiKey" (obj "targetHeaders" (obj "names" (arr (getf credential :header)))
                                           "value" (obj "template" (getf credential :template))))))))

(defun session-security-profile (session credentials claim)
  (obj "apiVersion" (format nil "~A/~A" +security-profile-group+ +security-profile-version+)
       "kind" "SecurityProfile"
       "metadata" (obj "name" (policy-name session)
                       "labels" (obj +label-managed+ "multigr8" +label-session+ session)
                       "ownerReferences" (if claim (arr (owner-reference claim)) :omit))
       "spec" (obj "selector" (obj "matchLabels" (obj +label-session+ session))
                   "rules" (coerce (mapcar (lambda (c) (credential-rule session c)) credentials)
                                   'vector))))

(defun approved-hosts (claim)
  (and claim (coerce (or (ignore-errors (parse-json (annotation claim (note "approved")))) #()) 'list)))

(defun cnp-path (&optional name)
  (group-path +cnp-group+ +cnp-version+ nil "clusternetworkpolicies" name))

(defun security-profile-path (&optional name)
  (group-path +security-profile-group+ +security-profile-version+ (sessions-namespace)
              "securityprofiles" name))

(defun prepare-egress (session spec)
  "Write SESSION's policy and credentials before its Pod starts; the environment
variables that carry its stand-ins (and how git finds them)."
  (when (eq (config-egress *config*) :gr8s)
    (let* ((claim (get-claim session))
           (hosts (session-hosts spec (approved-hosts claim)))
           (credentials (session-credentials spec)))
      (kube-apply (cnp-path (policy-name session)) (session-network-policy session hosts))
      (release-credentials session)
      (let ((env '()))
        (dolist (credential credentials)
          (let ((stand-in (new-stand-in (getf credential :prefix))))
            (kube-request "POST" (ns-path (sessions-namespace) "secrets")
                          :body (credential-secret session credential stand-in claim))
            (push (env-var (getf credential :env) stand-in) env)
            (when (equal (getf credential :env) "GIT_TOKEN")
              (push (env-var "GH_TOKEN" stand-in) env))))
        (when credentials
          (kube-apply (security-profile-path (policy-name session))
                      (session-security-profile session credentials claim)))
        (nreverse env)))))

(defun release-credentials (session)
  (ignore-errors
   (kube-request "DELETE" (ns-path (sessions-namespace) "secrets")
                 :query `(("labelSelector" . ,(format nil "~A,~A=~A" +selector+ +label-session+ session)))))
  (ignore-errors (kube-request "DELETE" (security-profile-path (policy-name session)) :not-found nil)))

(defun release-egress (session)
  "Remove SESSION's policy and credentials, as its Pod goes."
  (when (eq (config-egress *config*) :gr8s)
    (ignore-errors (kube-request "DELETE" (cnp-path (policy-name session)) :not-found nil))
    (release-credentials session)))

;;; Approvals
;;;
;;; A session Pod is labelled gr8s.io/gr8-ask, so the node holds a connection
;;; to a host its policy refuses for up to 60 seconds and reports a PENDING flow.
;;; Allowing adds the host to the session's policy (and records it on the claim,
;;; so a later Pod gets it too); refusing labels the Pod, as gr8 does.

(defun refuse-label (host)
  (format nil "gr8s.io/refuse-~A" (subseq (hex (sha256 (string-downcase host))) 0 16)))

(defun allow-host (session host)
  (let* ((claim (or (get-claim session) (bad-request "no session ~A" session)))
         (approved (remove-duplicates (append (approved-hosts claim) (list (string-downcase host)))
                                      :test #'string=)))
    (unless (valid-hostname-p host) (bad-request "~S is not a hostname" host))
    (kube-merge-patch (ns-path (sessions-namespace) "persistentvolumeclaims" session)
                      (obj "metadata" (obj "annotations" (obj (note "approved")
                                                              (to-json (coerce approved 'vector))))))
    (when (eq (config-egress *config*) :gr8s)
      (kube-apply (cnp-path (policy-name session))
                  (session-network-policy session (session-hosts (claim-spec claim) approved))))
    approved))

(defun refuse-host (session host)
  (when (get-pod session)
    (kube-merge-patch (ns-path (sessions-namespace) "pods" session)
                      (obj "metadata" (obj "labels" (obj (refuse-label host) "true"))))))

(defun flow-host (flow)
  (or (jget flow "l7" "host") (jget flow "peerName")))

(defun pending-flow-p (flow)
  (and (equal (jget flow "verdict") "PENDING") (flow-host flow)))

(defun flows-path ()
  (format nil "/apis/gr8s.io/v1/namespaces/~A/flows" (sessions-namespace)))
