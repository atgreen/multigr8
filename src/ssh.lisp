;;;; SSH to chosen servers: an agent runs ssh HOST COMMAND, and gr8s's bastion logs in
;;;; with a key the session never holds (a Gr8Run credential of kind sshKey).
;;;;
;;;; Each server is the key ssh-HOST in the credentials Secret, holding its private
;;;; key, with an annotation of what isn't secret: its known_hosts, the user and port
;;;; to log in with, and which sessions get it, every session or those of the projects
;;;; named. The bastion checks the server's host key against that known_hosts before
;;;; it uses the key, and relays commands only, never a shell.

(in-package #:multigr8)

(defparameter +ssh-default-port+ 22)

(defun ssh-key-name (host) (format nil "ssh-~A" host))

(defun ssh-host-p (host)
  "True for a server's name: a hostname, no wildcard, short enough for the annotations
that go with it."
  (and (stringp host) (not (starts-with-p "*." host)) (<= (length host) 55)
       (valid-hostname-p host)))

(defun ssh-text (text)
  "TEXT pasted from a file: Unix line ends, no blank edges, one final newline."
  (let ((text (string-trim '(#\Space #\Tab #\Newline) (remove #\Return (or text "")))))
    (if (zerop (length text)) "" (format nil "~A~%" text))))

(defun ssh-fields (line)
  (split-sequence:split-sequence-if (lambda (c) (member c '(#\Space #\Tab))) line
                                    :remove-empty-subseqs t))

;;; Checking what the operator pastes

(defun openssh-key-cipher (key)
  "The cipher an openssh-key-v1 KEY is encrypted with (\"none\" when it isn't), or NIL
for a key in another format."
  (let* ((begin (search "-----BEGIN OPENSSH PRIVATE KEY-----" key))
         (end (and begin (search "-----END OPENSSH PRIVATE KEY-----" key))))
    (when (and begin end)
      (let* ((octets (base64-decode (subseq key (+ begin 35) end)))
             (magic (utf8 (format nil "openssh-key-v1~C" (code-char 0))))
             (start (length magic)))
        (when (and (> (length octets) (+ start 4))
                   (equalp magic (subseq octets 0 start)))
          (let ((size (reduce (lambda (n b) (+ (* n 256) b)) (subseq octets start (+ start 4)))))
            (when (<= (+ start 4 size) (length octets))
              (from-utf8 octets :start (+ start 4) :end (+ start 4 size)))))))))

(defun check-ssh-private-key (text)
  "TEXT as a private key gr8s's bastion can use, or a bad request saying why not."
  (let ((key (ssh-text text)))
    (unless (and (< 0 (length key) 16384)
                 (starts-with-p "-----BEGIN " key)
                 (search "PRIVATE KEY-----" key)
                 (search "-----END " key)
                 (every (lambda (c) (or (char= c #\Newline) (graphic-char-p c))) key))
      (bad-request "an SSH key is a private key file, -----BEGIN … PRIVATE KEY----- to its END line"))
    (when (or (search "ENCRYPTED" key)
              (let ((cipher (openssh-key-cipher key))) (and cipher (string/= cipher "none"))))
      (bad-request "the key has a passphrase, which the bastion can't type: make a key for this alone with ssh-keygen -N ''"))
    key))

(defun known-hosts-name (host port)
  "How known_hosts names HOST on PORT."
  (if (eql port 22) host (format nil "[~A]:~D" host port)))

(defun check-known-hosts (text host port)
  "TEXT as the known_hosts of HOST on PORT, or a bad request saying why not."
  (let* ((text (ssh-text text))
         (lines (loop for line in (split-sequence:split-sequence #\Newline text)
                      for trimmed = (string-trim '(#\Space #\Tab) line)
                      unless (or (zerop (length trimmed)) (char= (char trimmed 0) #\#))
                        collect trimmed))
         (name (known-hosts-name host port))
         (scan (format nil "ssh-keyscan~:[ -p ~D~;~*~] ~A" (eql port 22) port host)))
    (unless lines
      (bad-request "known_hosts for ~A is empty: paste what ~A prints, checked against the server" name scan))
    (when (> (length text) 65536) (bad-request "known_hosts for ~A is too long" name))
    (unless (every (lambda (c) (or (char= c #\Newline) (char= c #\Tab) (graphic-char-p c))) text)
      (bad-request "known_hosts for ~A holds characters a known_hosts file doesn't" name))
    (let ((entries (loop for line in lines
                         for fields = (ssh-fields line)
                         ;; @cert-authority or @revoked comes first, when there.
                         for names = (if (starts-with-p "@" (first fields)) (second fields) (first fields))
                         do (when (< (length fields) (if (starts-with-p "@" (first fields)) 4 3))
                              (bad-request "~S is not a known_hosts line: NAMES KEYTYPE KEY" line))
                         collect names)))
      (unless (some (lambda (names)
                      (or (starts-with-p "|1|" names) ; hashed: it may be this one
                          (member name (split-sequence:split-sequence #\, names) :test #'string-equal)))
                    entries)
        (bad-request "known_hosts names no key for ~A: paste what ~A prints" name scan)))
    text))

(defun check-ssh-user (user)
  "USER to log in as, or NIL for the bastion's default."
  (let ((user (and (stringp user) (string-trim " " user))))
    (cond ((or (null user) (zerop (length user))) nil)
          ((and (<= (length user) 32) (char/= (char user 0) #\-)
                (every (lambda (c) (or (alphanumericp c) (find c "._-"))) user))
           user)
          (t (bad-request "~S is not a user name" user)))))

(defun check-ssh-port (port)
  (cond ((or (null port) (eq port :null) (equal port "")) +ssh-default-port+)
        ((and (integerp port) (<= 1 port 65535)) port)
        ((and (stringp port) (every #'digit-char-p port) (<= 1 (parse-integer port) 65535))
         (parse-integer port))
        (t (bad-request "~S is not a port" port))))

(defun check-ssh-projects (projects)
  "NIL for every session, or the projects whose sessions get the server."
  (if (or (null projects) (eq projects :null))
      nil
      (let ((names (coerce projects 'list)))
        (unless names
          (bad-request "name the projects whose sessions get the server, or none for every session"))
        (dolist (name names) (validate-project-name name))
        (remove-duplicates names :test #'string= :from-end t))))

;;; What the credentials Secret holds

(defun ssh-settings-json (settings)
  "SETTINGS, a plist (:known-hosts :user :port :projects), as its annotation holds it."
  (to-json (obj "knownHosts" (getf settings :known-hosts)
                "user" (or (getf settings :user) :null)
                "port" (getf settings :port)
                "projects" (if (getf settings :projects) (coerce (getf settings :projects) 'vector) :null))))

(defun parse-ssh-settings (text)
  "The plist an annotation's TEXT holds, or NIL when it holds none."
  (let ((json (and text (ignore-errors (parse-json text)))))
    (when (and (hash-table-p json) (stringp (jget json "knownHosts")))
      (list :known-hosts (jget json "knownHosts")
            :user (jget json "user")
            :port (or (jget json "port") +ssh-default-port+)
            :projects (jlist json "projects")))))

(defun ssh-server-patch (host body now &key key-set)
  "The merge patch setting HOST's server from BODY (key, knownHosts, user, port,
projects), noting NOW. The key may be left out when one is set already (KEY-SET), to
change the rest."
  (unless (ssh-host-p host) (bad-request "~S is not a server's hostname" host))
  (unless (hash-table-p body) (bad-request "a server is a JSON object: key, knownHosts, user, port, projects"))
  (let* ((port (check-ssh-port (jget body "port")))
         (pasted (jget body "key"))
         (key (and (stringp pasted) (plusp (length (string-trim '(#\Space #\Newline #\Return) pasted)))
                   (check-ssh-private-key pasted)))
         (settings (list :known-hosts (check-known-hosts (jget body "knownHosts") host port)
                         :user (check-ssh-user (jget body "user"))
                         :port port
                         :projects (check-ssh-projects (gethash "projects" body)))))
    (unless (or key key-set) (bad-request "paste the private key sessions log in to ~A with" host))
    (obj "metadata" (obj "annotations" (obj (note (format nil "set-~A" (ssh-key-name host))) now
                                            (note (ssh-key-name host)) (ssh-settings-json settings)))
         "data" (if key (obj (ssh-key-name host) (base64-encode (utf8 key))) (obj)))))

(defun ssh-servers-from-secret (secret)
  "The servers the credentials SECRET holds, with key and settings both: plists
(:host :key :known-hosts :user :port :projects)."
  (let ((data (or (jget secret "data") (obj))))
    (sort (loop for name being the hash-keys of data using (hash-value value)
                for host = (and (starts-with-p "ssh-" name) (subseq name 4))
                for settings = (and host (ssh-host-p host)
                                    (parse-ssh-settings (annotation secret (note name))))
                when settings
                  collect (list* :host host
                                 :key (string-trim '(#\Space #\Newline #\Return) (from-utf8 (base64-decode value)))
                                 settings))
          #'string< :key (lambda (s) (getf s :host)))))

(defun ssh-server-for-spec-p (server spec)
  "True when SPEC's session gets SERVER: it's for every session, or for its project."
  (let ((projects (getf server :projects)))
    (or (null projects) (member (jget spec "project") projects :test #'equal))))

(defun ssh-credentials (servers spec)
  "The credentials SPEC's session gets for SERVERS, as SESSION-CREDENTIALS gives them."
  (loop for server in servers
        when (and (ssh-server-for-spec-p server spec) (plusp (length (getf server :key))))
          collect (list :key (ssh-key-name (getf server :host)) :kind "sshKey"
                        :token (format nil "~A~%" (getf server :key))
                        :known-hosts (getf server :known-hosts)
                        :hosts (list (getf server :host))
                        :user (getf server :user)
                        :ports (list (getf server :port)))))

(defun ssh-servers-env (credentials)
  "What tells the agent the servers it may reach, [USER@]HOST:PORT a word, or NIL."
  (let ((servers (loop for c in credentials
                       when (equal (getf c :kind) "sshKey")
                         collect (format nil "~@[~A@~]~A:~D" (getf c :user) (first (getf c :hosts))
                                         (first (getf c :ports))))))
    (and servers (list (env-var "MULTIGR8_SSH_SERVERS" (format nil "~{~A~^ ~}" servers))))))

;;; Reading them

(defun read-ssh-servers ()
  "The servers in the credentials Secret, keys and all."
  (with-home
    (when-let (path (credentials-path))
      (ssh-servers-from-secret (kube-request "GET" path :not-found nil)))))

(defun ssh-scopes (&key fresh)
  "Which sessions each server is for, read at most every 30 s unless FRESH."
  (let ((cached *ssh-hosts-cache*))
    (if (and cached (not fresh) (< (- (get-universal-time) (cdr cached)) 30))
        (car cached)
        (let ((scopes (mapcar (lambda (s) (list :host (getf s :host) :projects (getf s :projects)))
                              (ignore-errors (read-ssh-servers)))))
          (setf *ssh-hosts-cache* (cons scopes (get-universal-time)))
          scopes))))

(defun session-ssh-hosts (spec)
  "The servers SPEC's session may log in to, which its policy must let it reach."
  (when (eq (config-egress *config*) :gr8s)
    (loop for scope in (ssh-scopes)
          when (ssh-server-for-spec-p scope spec) collect (getf scope :host))))

;;; Setting them from the browser

(defun set-ssh-server (host body)
  "Set HOST's server from BODY; new sessions it is for get it."
  (with-home
    (unless (credentials-path) (bad-request "no credentials Secret: set MULTIGR8_CREDENTIALS"))
    (let* ((host (string-downcase (or host "")))
           (secret (kube-request "GET" (credentials-path) :not-found nil))
           (key-set (and secret (jget secret "data" (ssh-key-name host)) t)))
      (patch-credentials-secret (ssh-server-patch host body (iso-time) :key-set key-set))
      (setf *ssh-hosts-cache* nil)
      (log-info "SSH server ~A set from the browser" host)
      (obj "host" host "set" t))))
