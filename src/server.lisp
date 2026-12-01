;;;; The GUI's HTTP server: pages, the JSON API, events, terminals and hooks.

(in-package #:multigr8)

(defstruct request
  method path query headers body stream address)

(defvar *static-directory* nil "Where index.html and the other files the browser loads are.")
(defvar *listener* nil)
(defvar *allow-no-login* nil "Serve without a password: only for a GUI on the loopback.")

(defun request-header (request name) (header name (request-headers request)))
(defun query-param (request name) (cdr (assoc name (request-query request) :test #'string=)))

(defun read-request (stream address)
  (let ((line (read-crlf-line stream)))
    (when (and line (plusp (length line)))
      (let* ((parts (split-sequence:split-sequence #\Space line))
             (target (second parts))
             (question (position #\? target))
             (headers (read-headers stream)))
        (unless (and (= 3 (length parts)) (starts-with-p "HTTP/1." (third parts)))
          (error 'http-error :message "bad request line"))
        (make-request :method (first parts)
                      :path (url-decode (subseq target 0 question) :plus-is-space nil)
                      :query (and question (parse-query (subseq target (1+ question))))
                      :headers headers
                      :body (and (member (first parts) '("POST" "PUT" "PATCH" "DELETE") :test #'string=)
                                 (read-body stream headers :max (* 1024 1024)))
                      :stream stream :address address)))))

;;; Responses

(defparameter +security-headers+
  '(("X-Content-Type-Options" . "nosniff")
    ;; same-origin, not no-referrer: with no-referrer Chrome sends the login form's
    ;; POST with Origin: null, which the origin check must refuse. Other sites still
    ;; get no referrer.
    ("Referrer-Policy" . "same-origin")
    ("X-Frame-Options" . "DENY")
    ;; Inline styles, not scripts: xterm's renderer writes its colours into a <style>
    ;; element, and without them the terminal's text takes the page's.
    ("Content-Security-Policy" . "default-src 'self'; script-src 'self' https://cdn.jsdelivr.net; style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")))

(defun respond (request status &key (content-type "text/plain; charset=utf-8") body headers)
  (let ((body (and body (octets body))))
    (write-head (request-stream request)
                (format nil "HTTP/1.1 ~D ~A" status (status-text status))
                (append headers
                        `(("Content-Type" . ,content-type)
                          ("Content-Length" . ,(length (or body #())))
                          ("Cache-Control" . "no-store")
                          ("Connection" . "close"))
                        +security-headers+))
    (when body (write-sequence body (request-stream request)))
    (force-output (request-stream request))
    status))

(defun status-text (status)
  (case status (200 "OK") (201 "Created") (204 "No Content") (302 "Found") (400 "Bad Request")
    (401 "Unauthorized") (403 "Forbidden") (404 "Not Found") (405 "Method Not Allowed")
    (409 "Conflict") (429 "Too Many Requests") (500 "Internal Server Error") (502 "Bad Gateway")
    (t "Status")))

(defun respond-json (request value &key (status 200))
  (respond request status :content-type "application/json" :body (to-json value)))

(defun respond-error (request status message)
  (respond-json request (obj "error" message) :status status))

(defun redirect (request location &key headers)
  (respond request 302 :headers (cons (cons "Location" location) headers)))

(defparameter +static-types+
  '(("html" . "text/html; charset=utf-8") ("js" . "text/javascript; charset=utf-8")
    ("css" . "text/css; charset=utf-8") ("svg" . "image/svg+xml") ("png" . "image/png")
    ("webmanifest" . "application/manifest+json") ("json" . "application/json")))

(defun serve-static (request name)
  "The file NAME from the static directory: plain names only, nothing outside it."
  (let* ((dot (position #\. name :from-end t))
         (type (and dot (cdr (assoc (subseq name (1+ dot)) +static-types+ :test #'string=)))))
    (if (and type (every (lambda (c) (or (alphanumericp c) (find c "-_."))) name)
             (not (starts-with-p "." name)))
        (let ((file (merge-pathnames name *static-directory*)))
          (if (probe-file file)
              (respond request 200 :content-type type :body (read-file-into-byte-vector file))
              (respond request 404 :body "not found")))
        (respond request 404 :body "not found"))))

;;; Login and origin

(defun request-secure-p (request)
  (or (equal (request-header request "x-forwarded-proto") "https")
      (and (config-origin *config*) (starts-with-p "https:" (config-origin *config*)))))

(defun logged-in-p (request)
  (or *allow-no-login*
      (valid-login-cookie-p
       (cdr (assoc +cookie+ (parse-cookies (request-header request "cookie")) :test #'string=)))))

(defun same-origin-p (request)
  "True when the request comes from the GUI's own pages: its Origin is the
configured one, or names the host it was sent to."
  (let ((origin (request-header request "origin")))
    (cond ((null origin) nil)
          ((config-origin *config*) (string= origin (config-origin *config*)))
          (t (let ((host (request-header request "host")))
               (and host (or (string= origin (format nil "http://~A" host))
                             (string= origin (format nil "https://~A" host)))))))))

(defun handle-login (request)
  (let* ((form (parse-query (from-utf8 (or (request-body request) #()))))
         (password (or (cdr (assoc "password" form :test #'string=)) ""))
         (delay (login-delay (request-address request))))
    (unless (same-origin-p request)
      (log-warn "login refused: Origin ~S isn't this GUI's (Host ~S)"
                (request-header request "origin") (request-header request "host"))
      (return-from handle-login (respond request 403 :body "cross-origin login refused")))
    (when (plusp delay) (sleep delay))
    (if (check-password password (config-password-hash *config*))
        (progn (note-login (request-address request) t)
               (redirect request "/" :headers `(("Set-Cookie" . ,(cookie-header (make-login-cookie)
                                                                                 :secure (request-secure-p request))))))
        (progn (note-login (request-address request) nil)
               (log-warn "failed login from ~A" (request-address request))
               (redirect request "/static/login.html?failed=1")))))

;;; Routing

(defun path-parts (path)
  (split-sequence:split-sequence #\/ path :remove-empty-subseqs t))

(defun body-json (request)
  (let ((parsed (ignore-errors (parse-json (or (request-body request) #())))))
    (unless (hash-table-p parsed) (bad-request "expected a JSON object"))
    parsed))

(defun known-session (name)
  (unless (with-state (let ((r (gethash name *sessions*))) (and r (session-claim r))))
    (error 'not-found))
  name)

(define-condition not-found (error) ())

(defun dispatch (request)
  (let* ((method (request-method request))
         (parts (path-parts (request-path request)))
         (api (equal (first parts) "api")))
    (flet ((route (m &rest pattern)
             (and (string= method m)
                  (= (length parts) (length pattern))
                  (every (lambda (p x) (or (eq p '*) (string= p x))) pattern parts)))
           ;; The audit log (multigr8-uuz.2): what the operator did, once it is done.
           (did (name action detail)
             (audit name action detail :user (format nil "operator@~A" (request-address request)))
             name))
      (cond
        ((route "GET" "healthz") (respond request 200 :body "ok"))
        ((and (= 2 (length parts)) (string= (first parts) "hook") (string= method "POST"))
         (handle-hook request (second parts)))
        ((route "GET" "static" '*) (serve-static request (second parts)))
        ((route "GET" "manifest.webmanifest") (serve-static request "manifest.webmanifest"))
        ((route "POST" "login") (handle-login request))
        ((not (logged-in-p request))
         (if (or api (equal (first parts) "ws"))
             (respond-error request 401 "log in first")
             (redirect request "/static/login.html")))
        ((and (not (string= method "GET")) (not (same-origin-p request)))
         (respond-error request 403 "cross-origin request refused"))
        ((route "POST" "logout")
         (redirect request "/static/login.html"
                   :headers `(("Set-Cookie" . ,(cookie-header "" :max-age 0)))))
        ((or (route "GET") (route "GET" "index.html")) (serve-static request "index.html"))
        ((route "GET" "api" "config")
         (respond-json request
                       (obj "agents" (coerce (loop for a in *agents*
                                                   collect (obj "name" (agent-name a)
                                                                "description" (agent-description a)
                                                                "hosts" (coerce (agent-hosts a) 'vector)))
                                             'vector)
                            "egress" (string-downcase (config-egress *config*))
                            "sizes" (coerce (cons "standard" (mapcar #'size-name (config-sizes *config*))) 'vector)
                            "maxRunning" (or (config-max-running *config*) :null)
                            "namespace" (sessions-namespace)
                            "notify" (and (config-notify-url *config*) t))))
        ((route "GET" "api" "sessions") (respond-json request (sessions-json)))
        ((route "GET" "api" "missions") (respond-json request (missions-json)))
        ((route "GET" "api" "search")
         (respond-json request (search-sessions (query-param request "q"))))
        ((route "GET" "api" "lessons")
         (respond-json request (obj "project" (query-param request "project")
                                    "lessons" (or (project-lessons (query-param request "project")) ""))))
        ((route "POST" "api" "lessons")
         (let ((body (body-json request)))
           (respond-json request (keep-lesson (jget body "project") (jget body "lesson")) :status 201)))
        ((route "GET" "api" "templates")
         (respond-json request (templates-json)))
        ((route "POST" "api" "templates")
         (let ((body (body-json request)))
           (respond-json request
                         (obj "key" (save-template (or (jget body "name") "")
                                                   (jget body "kind")
                                                   (template-source (jget body "kind") (jget body "from"))))
                         :status 201)))
        ((route "POST" "api" "templates" '* "use")
         (respond-json request (use-template (third parts)) :status 201))
        ((route "DELETE" "api" "templates" '*)
         (respond-json request (delete-template (third parts))))
        ((route "GET" "api" "spend")
         (respond-json request (obj "days" (spend-days) "estimate" t)))
        ((route "GET" "api" "health")
         (respond-json request (health-figures)))
        ((route "GET" "api" "capacity")
         (respond-json request (capacity-json)))
        ((route "POST" "api" "missions" '* "budget")
         (respond-json request (raise-budget (third parts) (jget (body-json request) "budget"))))
        ((route "POST" "api" "missions" '* "keep")
         (respond-json request (keep-mission-session (third parts) (jget (body-json request) "session"))))
        ((route "POST" "api" "missions")
         (respond-json request (obj "name" (create-mission (body-json request))) :status 201))
        ((route "GET" "api" "github-issues")
         (respond-json request (coerce (github-issues (query-param request "repo") (query-param request "label"))
                                       'vector)))
        ((route "POST" "api" "sessions")
         (let ((name (create-session (body-json request))))
           (did name "create" "made the session")
           (respond-json request (obj "name" name) :status 201)))
        ((route "GET" "api" "sessions" '* "snapshots")
         (respond-json request (coerce (session-snapshots (known-session (third parts))) 'vector)))
        ((route "POST" "api" "sessions" '* "rewind")
         (respond-json request (obj "name" (fork-session (known-session (third parts))
                                                         :snapshot (jget (body-json request) "snapshot")))
                       :status 201))
        ((route "POST" "api" "sessions" '* "fork")
         (respond-json request (obj "name" (fork-session (known-session (third parts)))) :status 201))
        ((route "POST" "api" "sessions" '* "start")
         (respond-json request (obj "name" (did (start-session (known-session (third parts))) "start" "started it"))))
        ((route "POST" "api" "sessions" '* "input")
         (let ((body (body-json request)))
           (respond-json request (obj "name" (did (send-input (known-session (third parts)) (or (jget body "text") "")
                                                              :enter (jget body "enter"))
                                                  ;; What was typed may be a secret: only how much.
                                                  "input" (format nil "typed ~D characters~:[~;, then Enter~]"
                                                                  (length (or (jget body "text") "")) (jget body "enter")))))))
        ((route "POST" "api" "sessions" '* "restart")
         (respond-json request (obj "name" (did (restart-session (known-session (third parts))) "restart" "restarted its agent"))))
        ((route "POST" "api" "sessions" '* "stop")
         (respond-json request (obj "name" (did (stop-session (known-session (third parts))) "stop" "stopped the session"))))
        ((route "PATCH" "api" "sessions" '*)
         (let ((name (known-session (third parts)))
               (body (body-json request)))
           (multiple-value-bind (tags tags-p) (gethash "tags" body)
             (when tags-p
               (set-session-tags name (if (eq tags :null) #() tags))
               (let ((tags (if (eq tags :null) '() (coerce tags 'list))))
                 (did name "tag" (if tags (format nil "set tags ~{#~A~^ ~}" tags) "cleared its tags")))))
           (multiple-value-bind (mission mission-p) (gethash "mission" body)
             (when mission-p
               (set-session-mission name (if (eq mission :null) "" mission))
               (did name "move" (format nil "moved it to mission ~A" (if (eq mission :null) "none" mission)))))
           (respond-json request (obj "name" name))))
        ((route "DELETE" "api" "sessions" '*)
         (let ((name (known-session (third parts))))
           (did name "delete" "deleted the session and its workspace")
           (respond-json request (obj "name" (delete-session name)))))
        ((route "GET" "api" "sessions" '* "review")
         (respond-json request (session-review (known-session (third parts)))))
        ((route "POST" "api" "sessions" '* "push")
         (let* ((name (known-session (third parts))) (result (push-branch name)))
           (did name "push" (if (jget result "ok") "pushed its branch" "tried to push its branch"))
           (respond-json request result)))
        ((route "POST" "api" "sessions" '* "pr")
         (let* ((name (known-session (third parts))) (result (open-pr name)))
           (did name "open-pr" (format nil "opened pull request #~A" (jget result "number")))
           (respond-json request result :status 201)))
        ((route "POST" "api" "sessions" '* "merge")
         (let* ((name (known-session (third parts))) (result (merge-pr name)))
           (did name "merge" "squash-merged its pull request")
           (respond-json request result)))
        ((route "POST" "api" "sessions" '* "check")
         (respond-json request (run-check (known-session (third parts))) :status 202))
        ((route "GET" "api" "sessions" '* "checks")
         (respond-json request (session-checks (known-session (third parts)))))
        ((route "GET" "api" "sessions" '* "overlaps")
         (respond-json request (session-overlaps (known-session (third parts)))))
        ((route "GET" "api" "sessions" '* "summary")
         (respond-json request (session-summary (known-session (third parts)))))
        ((route "GET" "api" "sessions" '* "timeline")
         (respond-json request (session-timeline (known-session (third parts)))))
        ((route "GET" "api" "sessions" '* "screen")
         (let ((record (session-record (known-session (third parts)))))
           (respond-json request (obj "text" (or (session-screen record) "")
                                      "time" (if (session-screen-time record) (iso-time (session-screen-time record)) :null)))))
        ((route "GET" "api" "sessions" '* "history")
         (respond-json request (session-history (known-session (third parts)))))
        ((route "POST" "api" "sessions" '* "approvals")
         (let ((body (body-json request)))
           (let* ((name (known-session (third parts)))
                  (host (or (jget body "host") (bad-request "no host")))
                  (allow (eq (jget body "allow") t))
                  (result (answer-approval name host allow)))
             (did name (if allow "approve-host" "refuse-host") (format nil "~:[refused~;allowed~] ~A" allow host))
             (respond-json request (obj "result" result)))))
        ((route "GET" "api" "events") (serve-events request))
        ((route "GET" "ws" "sessions" '* "terminal")
         (if (same-origin-p request)
             (serve-terminal request (known-session (third parts)))
             (respond-error request 403 "cross-origin WebSocket refused")))
        (t (if api
               (respond-error request 404 "not found")
               (respond request 404 :body "not found")))))))

(defun dispatch-hooks (request)
  "The hook port: what session Pods may reach, and nothing else."
  (let ((parts (path-parts (request-path request))))
    (cond ((and (string= (request-method request) "POST") (= 2 (length parts))
                (string= (first parts) "hook"))
           (handle-hook request (second parts)))
          ((and (string= (request-method request) "GET") (equal parts '("healthz")))
           (respond request 200 :body "ok"))
          (t (respond request 404 :body "not found")))))

(defun handle-request (request &key hooks-only)
  (handler-case (if hooks-only (dispatch-hooks request) (dispatch request))
    (bad-request (e) (respond-error request 400 (bad-request-message e)))
    (not-found () (respond-error request 404 "no such session"))
    (kube-error (e)
      (log-warn "~A ~A: ~A" (request-method request) (request-path request) e)
      (respond-error request (if (member (kube-error-status e) '(409 422)) 409 502)
                     (kube-error-message e)))))

;;; Hooks

(defun handle-hook (request name)
  (let* ((authorization (or (request-header request "authorization") ""))
         (token (and (starts-with-p "Bearer " authorization) (subseq authorization 7))))
    (if (and token (constant-time-equal token (hook-token name))
             (with-state (gethash name *sessions*)))
        (let ((state (or (query-param request "state") "")))
          (cond ((string= state "activity") (record-activity name))
                ((string= state "doing") (record-doing name (from-utf8 (or (request-body request) #()))))
                ((string= state "screen") (record-screen name (from-utf8 (or (request-body request) #()))))
                ((string= state "spend") (record-spend name (from-utf8 (or (request-body request) #()))))
                (t
               (record-hook name state (hook-detail state (from-utf8 (or (request-body request) #()))))))
          (respond request 204))
        (progn (note-hook-refused)
               (respond request 403 :body "no")))))

;;; Events

(defun serve-events (request)
  (let ((stream (request-stream request))
        (subscriber (subscribe)))
    (unwind-protect
         (handler-case
             (progn
               (write-head stream "HTTP/1.1 200 OK"
                           (append '(("Content-Type" . "text/event-stream")
                                     ("Cache-Control" . "no-store")
                                     ("X-Accel-Buffering" . "no"))
                                   +security-headers+))
               (write-ascii (format nil "event: sessions~%data: ~A~%~%" (to-json (sessions-json))) stream)
               (write-ascii (format nil "event: missions~%data: ~A~%~%" (to-json (missions-json))) stream)
               (force-output stream)
               (loop while *running*
                     do (let ((message (next-message subscriber 25)))
                          (write-ascii (or message (format nil ": keepalive~%~%")) stream)
                          (force-output stream))))
           (error () nil))
      (unsubscribe subscriber))))

;;; Terminals

(defun websocket-handshake (request &optional protocol)
  (let ((key (request-header request "sec-websocket-key")))
    (unless (and key (string-equal (request-header request "upgrade") "websocket"))
      (bad-request "expected a WebSocket"))
    (write-head (request-stream request) "HTTP/1.1 101 Switching Protocols"
                `(("Upgrade" . "websocket") ("Connection" . "Upgrade")
                  ("Sec-WebSocket-Accept" . ,(ws-accept-key key))
                  ("Sec-WebSocket-Protocol" . ,protocol)))
    (force-output (request-stream request))))

(defun serve-terminal (request name)
  "Relay the browser's WebSocket to `tmux attach` in session NAME's Pod."
  (websocket-handshake request)
  (let* ((browser (request-stream request))
         (lock (bt:make-lock "terminal writes"))
         (exec nil)
         (done nil))
    (flet ((send (opcode data)
             (bt:with-lock-held (lock)
               (unless done (ws-write-frame browser opcode data))))
           (finish ()
             (setf done t)
             (when exec (exec-close exec))))
      (handler-case
          (setf exec (open-exec (sessions-namespace) name "agent"
                                (append (session-tmux) '("attach-session" "-t" "main"))
                                :tty t))
        (error (e)
          (send +ws-text+ (to-json (obj "type" "error" "message" (princ-to-string e))))
          (ws-close browser :code 1011)
          (return-from serve-terminal)))
      (log-info "terminal opened on ~A from ~A" name (request-address request))
      (count-terminal 1)
      (let ((pump (bt:make-thread
                   (lambda ()
                     (let ((last-ping (get-universal-time)))
                       (exec-pump exec
                                  (lambda (data) (send +ws-binary+ data))
                                  :idle-seconds 5
                                  :on-idle (lambda ()
                                             (when (> (- (get-universal-time) last-ping) 25)
                                               (setf last-ping (get-universal-time))
                                               (ignore-errors (exec-ping exec))
                                               (ignore-errors (send +ws-ping+ #()))))))
                     (ignore-errors (send +ws-text+ (to-json (obj "type" "exit"))))
                     (bt:with-lock-held (lock)
                       (unless done (ws-close browser)))
                     (setf done t))
                   :name (format nil "terminal ~A" name))))
        (unwind-protect
             (handler-case
                 (loop until done
                       do (multiple-value-bind (opcode payload) (ws-read-message browser)
                            (cond ((or (null opcode) (eq opcode :close)) (return))
                                  ((= opcode +ws-binary+) (exec-write exec payload))
                                  ((= opcode +ws-text+)
                                   (let ((message (ignore-errors (parse-json payload))))
                                     (cond ((equal (jget message "type") "resize")
                                            (let ((cols (jget message "cols")) (rows (jget message "rows")))
                                              (when (and (integerp cols) (integerp rows)
                                                         (< 0 cols 1000) (< 0 rows 500))
                                                (exec-resize exec cols rows))))
                                           ((equal (jget message "type") "input")
                                            (exec-write exec (or (jget message "data") "")))))))))
               (error () nil))
          (finish)
          (count-terminal -1)
          (ignore-errors (bt:join-thread pump))
          (log-info "terminal closed on ~A" name))))))

;;; The listener

(defun serve-connection (socket &key hooks-only)
  (let* ((stream (usocket:socket-stream socket))
         (address (ignore-errors (format nil "~{~D~^.~}" (coerce (usocket:get-peer-address socket) 'list)))))
    (unwind-protect
         (handler-case
             (when-let (request (read-request stream address))
               (handle-request request :hooks-only hooks-only))
           (error (e)
             (unless (typep e '(or stream-error usocket:socket-error end-of-file))
               (log-warn "request from ~A: ~A" address e))
             (ignore-errors
              (respond (make-request :stream stream) 400 :body "bad request"))))
      (ignore-errors (force-output stream))
      (ignore-errors (usocket:socket-close socket)))))

(defvar *hook-listener* nil)

(defun start-listener (address port &key hooks-only)
  "Serve the GUI on ADDRESS:PORT, or with HOOKS-ONLY just the session hooks."
  (let ((listener (usocket:socket-listen address port :reuse-address t :backlog 64
                                                      :element-type '(unsigned-byte 8))))
    (if hooks-only (setf *hook-listener* listener) (setf *listener* listener))
    (spawn (if hooks-only "hook listener" "listener")
           (lambda ()
             (loop while *running*
                   do (handler-case
                          (let ((socket (usocket:socket-accept listener)))
                            (bt:make-thread (lambda () (serve-connection socket :hooks-only hooks-only))
                                            :name "connection"))
                        (error (e)
                          (when *running* (log-warn "accept: ~A" e) (sleep 0.1)))))))
    (log-info "listening~:[~; for hooks~] on http://~A:~D" hooks-only address port)
    listener))

(defun stop-listener ()
  (dolist (listener (list *listener* *hook-listener*))
    (when listener (ignore-errors (usocket:socket-close listener))))
  (setf *listener* nil *hook-listener* nil))
