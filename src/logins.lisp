;;;; Logging in once (multigr8-dfw): an agent's own login, captured once and shared
;;;; by every session, as gr8 --login shares one on a laptop.
;;;;
;;;; The operator logs in through the agent itself, in a session started for that
;;;; ("Log in to claude"), and saves it. The GUI reads the agent's login file there
;;;; and keeps its tokens in a Secret in the sessions' namespace, multigr8-login-AGENT,
;;;; shaped as gr8 --login keeps one (accessToken, refreshToken, expiresAt). Each
;;;; later session's Gr8Run names it ({login, secretRef}), and gr8s puts the access
;;;; token on the agent's requests and handles its refreshes against that one Secret,
;;;; so a refresh in one session rotates the token for all of them. The session's
;;;; own copy of the file holds placeholders where the tokens were, kept in the
;;;; ConfigMap multigr8-logins since it holds no secret, and written into the
;;;; session's home before the agent starts. It needs gr8s egress: without it,
;;;; nothing could stand in for the tokens.

(in-package #:multigr8)

(defparameter +stand-in-login-token+ "gr8s-injected"
  "What a session's login file holds where the tokens were, as gr8's StandInToken: the
proxy overwrites the header on the agent's requests, so any value would do.")

(defparameter +logins-config-map+ "multigr8-logins")

(defparameter *agent-logins*
  '(("claude" :file ".claude/.credentials.json" :access "claudeAiOauth/accessToken"
              :refresh "claudeAiOauth/refreshToken" :expires "claudeAiOauth/expiresAt")
    ("codex" :file ".codex/auth.json" :access "tokens/access_token"
             :refresh "tokens/refresh_token" :refreshed-at "last_refresh"))
  "Where each agent keeps its login, as gr8's presetLogins has it: the file, relative
to $HOME, and the key paths of its tokens.")

(defun login-spec (agent) (cdr (assoc agent *agent-logins* :test #'equal)))

(defun login-secret-name (agent) (format nil "multigr8-login-~A" agent))

(defun key-path-get (json path)
  (apply #'jget json (split-sequence:split-sequence #\/ path)))

(defun key-path-set (json path value)
  "Set PATH in JSON to VALUE, where the key is already there."
  (let* ((keys (split-sequence:split-sequence #\/ path))
         (parent (apply #'jget json (butlast keys))))
    (when (and (hash-table-p parent) (nth-value 1 (gethash (car (last keys)) parent)))
      (setf (gethash (car (last keys)) parent) value))))

(defun login-file-json (agent text)
  (let ((login (or (login-spec agent) (bad-request "multigr8 knows no login for ~A" agent)))
        (json (ignore-errors (parse-json text))))
    (unless (hash-table-p json) (bad-request "~A's login file isn't there yet: log in first" agent))
    (values json login)))

(defun login-file-tokens (agent text)
  "The access token, refresh token and expiry (milliseconds, as text, or NIL) in
AGENT's login file TEXT. Signals BAD-REQUEST when it holds none."
  (multiple-value-bind (json login) (login-file-json agent text)
    (let ((access (key-path-get json (getf login :access)))
          (refresh (key-path-get json (getf login :refresh)))
          (expires (and (getf login :expires) (key-path-get json (getf login :expires)))))
      (unless (and (stringp access) (plusp (length access)) (stringp refresh) (plusp (length refresh)))
        (bad-request "~A's login file holds no tokens: log in first" agent))
      (values access refresh (and (integerp expires) (princ-to-string expires))))))

(defun login-placeholder-file (agent text)
  "AGENT's login file TEXT with placeholders where its tokens were, as gr8's StandInFile
makes the sandbox's copy; Codex is told it refreshed now, so it doesn't at once."
  (multiple-value-bind (json login) (login-file-json agent text)
    (key-path-set json (getf login :access) +stand-in-login-token+)
    (key-path-set json (getf login :refresh) +stand-in-login-token+)
    (when (getf login :refreshed-at)
      (key-path-set json (getf login :refreshed-at) (iso-time)))
    (to-json json)))

;;; Stored logins

(defun logins-path () (ns-path (sessions-namespace) "configmaps" +logins-config-map+))

(defun read-login-files ()
  "Each stored login's placeholder file, by agent."
  (with-home
    (let ((data (handler-case (jget (kube-request "GET" (logins-path)) "data")
                  (kube-error (e) (if (eql 404 (kube-error-status e)) nil (error e))))))
      (if (hash-table-p data) data (obj)))))

(defun write-login-file (agent text)
  (with-home
    (let ((data (obj agent text)))
      (handler-case (kube-merge-patch (logins-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +logins-config-map+
                                                   "labels" (obj +label-managed+ "multigr8"))
                                   "data" data)))))))

(defvar *logins-seen* (make-hash-table :test 'equal :synchronized t)
  "Whether each cluster holds each agent's login Secret, and when that was read: by
(cluster agent), (held . time).")

(defun login-held-here-p (agent)
  "True when the cluster bound now holds AGENT's login Secret, read at most every
30 s. Each cluster keeps its own login (multigr8-j31.3): the GUI never copies one,
so another cluster holds no token of the GUI's own, and no two clusters' gr8s
refresh one login and spend each other's refresh token."
  (let* ((key (list (current-cluster-name) agent))
         (seen (gethash key *logins-seen*)))
    (if (and seen (< (- (get-universal-time) (cdr seen)) 30))
        (car seen)
        (car (setf (gethash key *logins-seen*)
                   (cons (and (ignore-errors
                               (kube-request "GET" (ns-path (sessions-namespace) "secrets" (login-secret-name agent))
                                             :not-found nil))
                              t)
                         (get-universal-time)))))))

(defun session-login (spec)
  "The stored login SPEC's session uses, (path . placeholder file), or NIL: with gr8s
egress, for an agent whose login is stored, on another cluster only when it holds
one, unless the session is the one logging in."
  (when (and (eq (config-egress *config*) :gr8s)
             (zerop (length (or (jget spec "login") ""))))
    (let* ((agent (jget spec "agent"))
           (login (login-spec agent))
           (file (and login (gethash agent (read-login-files)))))
      (and file (or (home-bound-p) (login-held-here-p agent))
           (cons (getf login :file) file)))))

(defun start-login (agent &optional cluster)
  "Start a session in which the operator logs AGENT in, to save afterwards, on the
cluster named CLUSTER or the GUI's own; its name."
  (let ((cluster (if cluster (or (find-cluster cluster) (bad-request "no cluster ~A" cluster)) (home-cluster))))
    (with-cluster (cluster)
      (unless (eq (config-egress *config*) :gr8s)
        (bad-request "logging in once needs gr8s egress (MULTIGR8_EGRESS=gr8s): it is gr8s that stands in for the tokens"))
      (unless (login-spec agent) (bad-request "multigr8 knows no login for ~A" agent))
      (create-session (obj "agent" agent "title" (format nil "Log in to ~A" agent) "repo" "" "prompt" ""
                           "login" agent)
                      :cluster cluster))))

(defun save-login (agent session)
  "Keep the login AGENT holds in SESSION: its tokens in the login's Secret, its file,
with placeholders, for later sessions."
  (with-session-cluster (session)
    (unless (session-record session) (bad-request "no session ~A" session))
    (let* ((login (or (login-spec agent) (bad-request "multigr8 knows no login for ~A" agent)))
           (text (multiple-value-bind (output failure)
                     (exec-run (sessions-namespace) session "agent"
                               (list "cat" (format nil "~A/~A" +home+ (getf login :file))) :max 65536)
                   (when failure (bad-request "~A in ~A has no login file yet: log in first" agent session))
                   output)))
      (multiple-value-bind (access refresh expires) (login-file-tokens agent text)
        (ignore-errors (kube-request "DELETE" (ns-path (sessions-namespace) "secrets" (login-secret-name agent))
                                     :not-found nil))
        (kube-request "POST" (ns-path (sessions-namespace) "secrets")
                      :body (obj "apiVersion" "v1" "kind" "Secret" "type" "Opaque"
                                 "metadata" (obj "name" (login-secret-name agent)
                                                 "labels" (obj +label-managed+ "multigr8"
                                                               "gr8s.io/gr8-login" agent))
                                 "stringData" (obj "accessToken" access "refreshToken" refresh
                                                   "expiresAt" (or expires :omit))))
        (write-login-file agent (login-placeholder-file agent text))
        (remhash (list (current-cluster-name) agent) *logins-seen*)
        (audit session "login" (format nil "stored ~A's login for every session" agent))
        (log-info "stored ~A's login, from session ~A" agent session)
        (obj "agent" agent "stored" t)))))

(defun remove-login (agent)
  "Forget AGENT's stored login: later sessions log in for themselves again."
  (unless (login-spec agent) (bad-request "multigr8 knows no login for ~A" agent))
  ;; From every cluster that holds one (multigr8-j31.3).
  (dolist (cluster (or *clusters* (list nil)))
    (with-cluster (cluster)
      (ignore-errors (kube-request "DELETE" (ns-path (sessions-namespace) "secrets" (login-secret-name agent))
                                   :not-found nil))
      (remhash (list (current-cluster-name) agent) *logins-seen*)))
  (ignore-errors (kube-merge-patch (logins-path) (obj "data" (obj agent :null))))
  (log-info "removed ~A's stored login" agent)
  (obj "agent" agent "stored" nil))

(defun logins-json ()
  (let ((files (read-login-files)))
    (coerce (loop for (agent) in *agent-logins*
                  collect (obj "agent" agent "stored" (and (gethash agent files) t)
                               "available" (eq (config-egress *config*) :gr8s)
                               ;; The other clusters that hold it, each its own (multigr8-j31.3).
                               "clusters" (coerce (loop for cluster in (rest *clusters*)
                                                        when (with-cluster (cluster)
                                                               (and (eq (config-egress *config*) :gr8s)
                                                                    (login-held-here-p agent)))
                                                          collect (cluster-name cluster))
                                                  'vector)))
            'vector)))
