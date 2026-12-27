;;;; Unit tests: everything that needs no cluster.

(in-package #:multigr8/tests)

(in-suite multigr8)

(defmacro with-config ((&rest options) &body body)
  `(let ((multigr8::*config* (multigr8::make-config :namespace "agents" :secret (multigr8::utf8 "k")
                                                    ,@options)))
     ,@body))

;;; Crypto and encodings

(test digests
  (is (string= "a9993e364706816aba3e25717850c26c9cd0d89d" (multigr8::hex (multigr8::sha1 "abc"))))
  (is (string= "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
               (multigr8::hex (multigr8::sha256 "abc"))))
  ;; RFC 4231 test case 2
  (is (string= "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
               (multigr8::hex (multigr8::hmac-sha256 "Jefe" "what do ya want for nothing?")))))

(test base64
  (is (string= "Zm9vYmFy" (multigr8::base64-encode "foobar")))
  (is (string= "Zm9vYg==" (multigr8::base64-encode "foob")))
  (is (string= "Zm9vYg" (multigr8::base64-encode "foob" :url t)))
  (is (equalp (multigr8::utf8 "foob") (multigr8::base64-decode "Zm9vYg==")))
  (is (equalp (multigr8::utf8 "foob") (multigr8::base64-decode "Zm9vYg")))
  (let ((bytes (multigr8::random-bytes 100)))
    (is (equalp bytes (multigr8::base64-decode (multigr8::base64-encode bytes :url t))))))

(test websocket-accept
  (is (string= "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" (multigr8::ws-accept-key "dGhlIHNhbXBsZSBub25jZQ=="))))

(test constant-time-equal
  (is (multigr8::constant-time-equal "abc" "abc"))
  (is (not (multigr8::constant-time-equal "abc" "abd")))
  (is (not (multigr8::constant-time-equal "abc" "abcd"))))

;;; JSON

(test json
  (let ((value (multigr8::parse-json "{\"a\": {\"b\": [1, 2, {\"c\": null}]}, \"t\": true, \"f\": false}")))
    (is (= 2 (multigr8::jget value "a" "b" 1)))
    (is (null (multigr8::jget value "a" "b" 2 "c")))
    (is (eq t (multigr8::jget value "t")))
    (is (null (multigr8::jget value "f")))
    (is (null (multigr8::jget value "missing" "deeper"))))
  (is (string= "{\"a\":1,\"b\":false}" (multigr8::to-json (multigr8::obj "a" 1 "b" nil "c" :omit))))
  (let ((o (multigr8::obj)))
    (setf (multigr8::jget o "x" "y") 3)
    (is (string= "{\"x\":{\"y\":3}}" (multigr8::to-json o)))))

;;; HTTP pieces

(defun octet-stream (string)
  (flexi-streams:make-in-memory-input-stream (multigr8::utf8 string)))

(test http-parsing
  (multiple-value-bind (scheme host port path) (multigr8::parse-url "https://example.com:6443/api/v1?x=1")
    (is (equal '("https" "example.com" 6443 "/api/v1?x=1") (list scheme host port path))))
  (is (equal '(("a" . "1 2") ("b" . "é")) (multigr8::parse-query "a=1+2&b=%C3%A9")))
  (is (string= "a%2Fb%20c" (multigr8::url-encode "a/b c")))
  (let* ((s (octet-stream (format nil "Content-Type: x~C~CX-Two:  2 ~C~C~C~Cbody" #\Return #\Newline
                                  #\Return #\Newline #\Return #\Newline)))
         (headers (multigr8::read-headers s)))
    (is (equal "2" (multigr8::header "x-two" headers)))))

(defun chunked (&rest pieces)
  "PIECES as a chunked body, ended by the zero-length chunk."
  (with-output-to-string (out)
    (dolist (piece pieces)
      (format out "~X~C~C~A~C~C" (length (multigr8::utf8 piece)) #\Return #\Newline piece #\Return #\Newline))
    (format out "0~C~C~C~C" #\Return #\Newline #\Return #\Newline)))

(test chunked-lines
  ;; Lines split across chunks, and chunks holding several lines.
  (let ((next (multigr8::make-line-reader
               (octet-stream (chunked "{\"a\":" (format nil "1}~%{\"b\":2") (format nil "}~%~%")))
               '(("transfer-encoding" . "chunked")))))
    (is (string= "{\"a\":1}" (funcall next)))
    (is (string= "{\"b\":2}" (funcall next)))
    (is (string= "" (funcall next)))
    (is (null (funcall next)))))

(test websocket-frames
  (dolist (mask '(nil t))
    (dolist (size '(0 5 125 126 300 70000))
      (let* ((payload (make-array size :element-type '(unsigned-byte 8) :initial-element 7))
             (out (flexi-streams:make-in-memory-output-stream)))
        (multigr8::ws-write-frame out multigr8::+ws-binary+ payload :mask mask)
        (multiple-value-bind (opcode read fin)
            (multigr8::ws-read-frame (flexi-streams:make-in-memory-input-stream
                                      (flexi-streams:get-output-stream-sequence out)))
          (is (= multigr8::+ws-binary+ opcode))
          (is (equalp payload read))
          (is (eq t fin)))))))

;;; Validation and names

(test validation
  (is (multigr8::valid-hostname-p "registry.npmjs.org"))
  (is (multigr8::valid-hostname-p "*.githubusercontent.com"))
  (is (not (multigr8::valid-hostname-p "localhost")))
  (is (not (multigr8::valid-hostname-p "bad_host.example")))
  (is (not (multigr8::valid-hostname-p "-x.example")))
  (is (multigr8::valid-branch-p "multigr8/fix-flaky-test"))
  (dolist (bad '("../x" "a..b" "-x" "x/" "x.lock" "a b" "a//b" ".x" ""))
    (is (not (multigr8::valid-branch-p bad)) "~S should be refused" bad))
  (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "nope")))
  (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "bash" "repo" "git@github.com:a/b")))
  (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "bash" "hosts" (vector "not a host"))))
  (is (multigr8::validate-spec (multigr8::obj "agent" "claude" "repo" "https://github.com/a/b"
                                              "branch" "x/y" "hosts" (vector "pypi.org")))))

(test names
  (is (string= "fix-the-flaky-raft-test" (multigr8::slug "Fix the flaky Raft test!")))
  (let ((name (multigr8::session-name-for (multigr8::obj "title" "Fix: the flaky test" "agent" "bash"))))
    (is (multigr8::starts-with-p "s-fix-the-flaky-test-" name))
    (is (<= (length name) 63))))

(test hook-token
  (with-config ()
    (is (string= "F780Xwd7U2dbjBruGkyPz_O3huyxmjOYJ2UoxOj4IXw" (multigr8::hook-token "s-x")))
    (is (string/= (multigr8::hook-token "s-x") (multigr8::hook-token "s-y")))))

;;; Pods

(defun find-named (name vector)
  (find name (coerce vector 'list) :key (lambda (x) (multigr8::jget x "name")) :test #'equal))

(test session-pod
  (with-config (:image "img" :hook-url "http://gui:8081")
    (let* ((spec (multigr8::obj "agent" "claude" "repo" "https://github.com/a/b" "branch" "x"
                                "prompt" "do it"))
           (pod (multigr8::build-pod "s-x" spec :credentials (list (multigr8::env-var "GIT_TOKEN" "gr8_1"))))
           (agent (multigr8::jget pod "spec" "containers" 0))
           (clone (multigr8::jget pod "spec" "initContainers" 0)))
      (is (eq nil (multigr8::jget pod "spec" "automountServiceAccountToken")))
      (is (eq t (multigr8::jget pod "spec" "securityContext" "runAsNonRoot")))
      ;; A dotted name is looked up as written first: the node's search domains don't
      ;; turn github.com into github.com.<the laptop's network> (multigr8-dmy.20).
      (is (equal "1" (multigr8::jget (find-named "ndots" (multigr8::jget pod "spec" "dnsConfig" "options")) "value")))
      (is (equal "RuntimeDefault" (multigr8::jget pod "spec" "securityContext" "seccompProfile" "type")))
      (is (equal "img" (multigr8::jget agent "image")))
      (is (equalp #("multigr8-session" "claude") (multigr8::jget agent "command")))
      (is (eq nil (multigr8::jget agent "securityContext" "allowPrivilegeEscalation")))
      ;; The prompt, then (with a repository) a word about its lessons (multigr8-uuz.3).
      (let ((prompt (multigr8::jget (find-named "MULTIGR8_PROMPT" (multigr8::jget agent "env")) "value")))
        (is (eql 0 (search "do it" prompt)))
        (is (search ".multigr8/lessons.md" prompt)))
      (is (equal (multigr8::hook-token "s-x")
                 (multigr8::jget (find-named "MULTIGR8_HOOK_TOKEN" (multigr8::jget agent "env")) "value")))
      (is (find-named "GIT_TOKEN" (multigr8::jget clone "env")))
      (is (equal "s-x" (multigr8::jget pod "metadata" "labels" "multigr8.gr8s.io/session")))
      (is (null (multigr8::jget pod "metadata" "labels" "gr8s.io/gr8-ask")))
      (is (null (find-named "egress-trust" (multigr8::jget pod "spec" "volumes"))))))
  (with-config (:egress :gr8s :toolkit "tk")
    (let ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash"))))
      (is (equal "true" (multigr8::jget pod "metadata" "labels" "gr8s.io/gr8-ask")))
      (is (equal "gr8s-egress" (multigr8::jget (find-named "egress-trust" (multigr8::jget pod "spec" "volumes"))
                                               "projected" "sources" 0 "clusterTrustBundle" "name")))
      (is (equal "tk" (multigr8::jget (find-named "toolkit" (multigr8::jget pod "spec" "volumes"))
                                      "configMap" "name")))
      (is (search "toolkit.txz" (multigr8::jget pod "spec" "initContainers" 0 "command" 2))))))

;; Sessions under gr8 (multigr8-1uy.7): gr8 from an image volume is the agent
;; container's first process, and a fenced Pod carries gr8's sandbox labels.
(test session-pod-under-gr8
  ;; By default an init container copies gr8 into an emptyDir: Pod Security
  ;; restricted allows no image volume (multigr8-1uy.14).
  (with-config (:image "img" :gr8-image "registry.example/gr8@sha256:abc")
    (let* ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude")))
           (agent (multigr8::jget pod "spec" "containers" 0))
           (copier (find-named "gr8" (multigr8::jget pod "spec" "initContainers")))
           (volume (find-named "gr8" (multigr8::jget pod "spec" "volumes"))))
      (is (multigr8::jget volume "emptyDir"))
      (is (null (multigr8::jget volume "image")))
      (is (equal "registry.example/gr8@sha256:abc" (multigr8::jget copier "image")))
      (is (equalp #("/gr8" "--install" "/opt/gr8") (multigr8::jget copier "command")))
      (is (eq nil (multigr8::jget copier "securityContext" "allowPrivilegeEscalation")))
      (is (null (multigr8::jget (find-named "gr8" (multigr8::jget copier "volumeMounts")) "readOnly")))
      (is (eq t (multigr8::jget (find-named "gr8" (multigr8::jget agent "volumeMounts")) "readOnly")))
      (is (equal "/opt/gr8/gr8" (multigr8::jget agent "command" 0)))
      ;; The namespace's quota needs limits on every container, init ones too.
      (dolist (container (append (coerce (multigr8::jget pod "spec" "initContainers") 'list)
                                 (coerce (multigr8::jget pod "spec" "containers") 'list)))
        (is (multigr8::jget container "resources" "limits" "cpu") "~A has a CPU limit" (multigr8::jget container "name"))
        (is (multigr8::jget container "resources" "limits" "memory") "~A has a memory limit" (multigr8::jget container "name")))))
  (with-config (:image "img" :gr8-image "registry.example/gr8@sha256:abc" :gr8-mount :image)
    (let* ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude")))
           (agent (multigr8::jget pod "spec" "containers" 0))
           (volume (find-named "gr8" (multigr8::jget pod "spec" "volumes"))))
      (is (equal "registry.example/gr8@sha256:abc" (multigr8::jget volume "image" "reference")))
      (is (equal "IfNotPresent" (multigr8::jget volume "image" "pullPolicy")))
      (let ((mount (find-named "gr8" (multigr8::jget agent "volumeMounts"))))
        (is (equal "/opt/gr8" (multigr8::jget mount "mountPath")))
        (is (eq t (multigr8::jget mount "readOnly"))))
      (is (equalp #("/opt/gr8/gr8" "--in-pod" "--cwd" "/home/agent" "--" "multigr8-session" "claude")
                  (multigr8::jget agent "command")))
      ;; The clone isn't the agent: it runs as before, and no copier is needed.
      (is (null (find-named "gr8" (multigr8::jget pod "spec" "initContainers" 0 "volumeMounts"))))
      (is (null (find-named "gr8" (multigr8::jget pod "spec" "initContainers"))))
      ;; Unfenced, gr8s isn't asked to treat it as a sandbox, whose egress it would deny.
      (is (null (multigr8::jget pod "metadata" "labels" "gr8s.io/gr8-command")))))
  (with-config (:toolkit "tk" :gr8-image "g")
    (is (equal "/home/agent/.multigr8/toolkit/bin/multigr8-session"
               (multigr8::jget (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash"))
                               "spec" "containers" 0 "command" 5))))
  (with-config ()
    (let ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash"))))
      (is (null (find-named "gr8" (multigr8::jget pod "spec" "volumes"))))
      (is (equalp #("multigr8-session" "bash") (multigr8::jget pod "spec" "containers" 0 "command")))))
  (with-config (:egress :gr8s)
    (let ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude"))))
      (is (equal "claude" (multigr8::jget pod "metadata" "labels" "gr8s.io/gr8-command")))
      (is (equal "s-x" (multigr8::jget pod "metadata" "labels" "gr8s.io/gr8-run")))
      (is (equal "gr8s.io/NetworkReady" (multigr8::jget pod "spec" "readinessGates" 0 "conditionType"))))))

(test claim-round-trip
  (with-config ()
    (let* ((spec (multigr8::obj "agent" "bash" "repo" "https://github.com/a/b" "branch" "x"
                                "title" "T" "hosts" (vector "pypi.org")))
           (claim (multigr8::build-claim "s-x" spec))
           (back (multigr8::claim-spec claim)))
      (is (equal "running" (multigr8::jget back "desired")))
      (dolist (key '("agent" "repo" "branch" "title"))
        (is (equal (multigr8::jget spec key) (multigr8::jget back key))))
      (is (equalp #("pypi.org") (multigr8::jget back "hosts"))))))

(test pod-lost
  (flet ((pod (phase &optional reason container-reason)
           (multigr8::parse-json
            (format nil "{\"status\":{\"phase\":~S~@[,\"reason\":~S~],\"containerStatuses\":[{\"state\":{\"terminated\":{\"reason\":~S}}}]}}"
                    phase reason (or container-reason "Error")))))
    (is (multigr8::pod-lost-p (pod "Failed" "NodeShutdown")))
    (is (multigr8::pod-lost-p (pod "Failed" nil "ContainerStatusUnknown")))
    (is (not (multigr8::pod-lost-p (pod "Failed"))))
    (is (not (multigr8::pod-lost-p (pod "Running"))))
    ;; Unknown is its node not answering: lost once the node is gone, or not Ready
    ;; for long; not while its node restarts, as during an upgrade (2026-12-04 the GUI
    ;; replaced three live sessions while gr8s-local's agent restarted for a minute).
    (flet ((node (ready since)
             (multigr8::obj "status" (multigr8::obj "conditions"
                                                    (multigr8::arr (multigr8::obj "type" "Ready" "status" ready
                                                                                  "lastTransitionTime" since))))))
      (let ((now (multigr8::parse-iso-time "2026-12-04T05:00:00Z")))
        (is (multigr8::pod-lost-p (pod "Unknown") :node :gone :now now))
        (is (multigr8::pod-lost-p (pod "Unknown") :node (node "Unknown" "2026-12-04T04:54:00Z") :now now)
            "not Ready for six minutes")
        (is (not (multigr8::pod-lost-p (pod "Unknown") :node (node "Unknown" "2026-12-04T04:59:00Z") :now now))
            "not Ready for a minute")
        (is (not (multigr8::pod-lost-p (pod "Unknown") :node (node "True" "2026-12-04T04:59:30Z") :now now))
            "Ready again")
        (is (not (multigr8::pod-lost-p (pod "Unknown") :now now)) "a node it can't see: wait")))))

;;; Egress

;; One compiler (docs/prd.md, Phase 7): a session's fence is a Gr8Run, which gr8s
;; turns into the policy objects; the GUI builds none itself (multigr8-1uy.7).
(test session-gr8run
  (with-config (:egress :gr8s)
    (let* ((spec (multigr8::obj "agent" "claude" "repo" "https://github.com/atgreen/gr8" "hosts" (vector "pypi.org")))
           (hosts (multigr8::session-hosts spec '("example.com")))
           (credential (list :key "git-github.com" :env "GIT_TOKEN" :token "ghp_real"
                             :hosts '("github.com" "api.github.com") :header "authorization"
                             :template "Bearer {{ .Token }}" :prefix ""
                             :paths (multigr8::git-credential-rule-paths "https://github.com/atgreen/gr8.git")
                             :read-paths '("=/user")))
           (claim (multigr8::obj "metadata" (multigr8::obj "name" "s-x" "uid" "u-1")))
           (run (multigr8::session-gr8run "s-x" spec hosts (list credential) claim))
           (policy (multigr8::jget run "spec" "policy"))
           (wanted (multigr8::jget policy "credentials" 0)))
      (is (member "api.anthropic.com" hosts :test #'string=))
      (is (member "github.com" hosts :test #'string=))
      (is (member "pypi.org" hosts :test #'string=))
      (is (member "example.com" hosts :test #'string=))
      (is (equal "gr8.gr8s.io/v1alpha1" (multigr8::jget run "apiVersion")))
      (is (equal "Gr8Run" (multigr8::jget run "kind")))
      (is (equal "s-x" (multigr8::jget run "metadata" "name")))
      (is (equal "s-x" (multigr8::jget run "metadata" "labels" "multigr8.gr8s.io/session")))
      ;; It goes with the session's claim.
      (is (equal "u-1" (multigr8::jget run "metadata" "ownerReferences" 0 "uid")))
      (is (equal "s-x" (multigr8::jget run "spec" "pod")))
      (is (equal "claude" (multigr8::jget run "spec" "command")))
      (is (equalp (coerce hosts 'vector) (multigr8::jget policy "hosts")))
      ;; A credential names the Secret holding the token, never the token.
      (is (equal "s-x-git-github.com" (multigr8::jget wanted "secretRef" "name")))
      (is (equal "token" (multigr8::jget wanted "secretRef" "key")))
      (is (not (search "ghp_real" (multigr8::to-json run))))
      (is (equal "GIT_TOKEN" (multigr8::jget wanted "env")))
      (is (equalp #("github.com" "api.github.com") (multigr8::jget wanted "hosts")))
      (is (equal "authorization" (multigr8::jget wanted "header")))
      (is (equal "Bearer {{ .Token }}" (multigr8::jget wanted "template")))
      (is (equalp #("/atgreen/gr8.git/" "/atgreen/gr8/" "/repos/atgreen/gr8/" "=/repos/atgreen/gr8" "=/graphql")
                  (multigr8::jget wanted "paths")))
      ;; gh auth status reads the account; the token can't change it (GET and HEAD only).
      (is (equalp #("=/user") (multigr8::jget wanted "readPaths")))
      (let ((secret (multigr8::credential-secret "s-x" credential claim)))
        (is (equal "ghp_real" (multigr8::jget secret "stringData" "token")))
        (is (equal "s-x-git-github.com" (multigr8::jget secret "metadata" "name")))
        ;; gr8s mints the stand-in now.
        (is (null (multigr8::jget secret "metadata" "annotations")))))
    (is (not (fboundp 'multigr8::session-network-policy)))
    (is (not (fboundp 'multigr8::session-security-profile)))))

(test gr8run-stand-ins
  ;; The environment a session's Pod gets, from what gr8s published on its Gr8Run.
  (let* ((run (multigr8::obj "spec" (multigr8::obj "policy" (multigr8::obj "credentials" (vector (multigr8::obj) (multigr8::obj))))
                             "status" (multigr8::obj "credentials"
                                                     (vector (multigr8::obj "index" 0 "standIn" "sk-ant-oat01-gr8_a"
                                                                            "env" "CLAUDE_CODE_OAUTH_TOKEN")
                                                             (multigr8::obj "index" 1 "standIn" "gr8_b" "env" "GIT_TOKEN")))))
         (env (multigr8::gr8run-stand-in-env run)))
    (is (equal '("CLAUDE_CODE_OAUTH_TOKEN" "GIT_TOKEN" "GH_TOKEN")
               (mapcar (lambda (e) (multigr8::jget e "name")) env)))
    (is (equal "gr8_b" (multigr8::jget (third env) "value"))))
  ;; Not yet: a credential without its stand-in.
  (is (null (multigr8::gr8run-stand-in-env
             (multigr8::obj "spec" (multigr8::obj "policy" (multigr8::obj "credentials" (vector (multigr8::obj))))
                            "status" (multigr8::obj)))))
  ;; None asked for: ready at once, with nothing to add.
  (is (eq t (nth-value 1 (multigr8::gr8run-stand-in-env (multigr8::obj "spec" (multigr8::obj)))))))

;; Subscriptions only (multigr8-qkz): an API key in the credentials Secret gets no
;; stand-in, and the GUI says so once.
(test subscriptions-only
  (is (equal '("claude-oauth-token")
             (mapcar #'multigr8::credential-kind-key multigr8::*credential-kinds*)))
  (let ((multigr8::*warned-refused-credentials* '())
        (tokens (make-hash-table :test 'equal)))
    (setf (gethash "anthropic-api-key" tokens) "sk-ant-api03-x"
          (gethash "claude-oauth-token" tokens) "sk-ant-oat01-x")
    (is (equal '("anthropic-api-key") (multigr8::warn-refused-credentials tokens)))
    (is (null (multigr8::warn-refused-credentials tokens)))))

;;; Subscription usage (multigr8-6lz.1)

(defun usage-report (five five-reset &optional seven seven-reset)
  (multigr8::to-json
   (multigr8::obj "rate_limits"
                  (multigr8::obj "five_hour" (if five (multigr8::obj "used_percentage" five "resets_at" five-reset) :omit)
                                 "seven_day" (if seven (multigr8::obj "used_percentage" seven "resets_at" seven-reset) :omit)))))

(test usage-reports
  (let ((epoch (encode-universal-time 0 0 0 1 1 1970 0)))
    (is (equal (list (list "fiveHour" 42 (+ epoch 1800000000)))
               (multigr8::parse-usage-report (usage-report 41.6 1800000000))))
    ;; An API-key session, or one before its first answer, has none.
    (is (null (multigr8::parse-usage-report "{\"cost\":{\"total_cost_usd\":1}}")))
    (is (null (multigr8::parse-usage-report "not json")))))

(test usage-only-grows-within-a-window
  (let* ((multigr8::*usage* (make-hash-table :test 'equal))
         (epoch (encode-universal-time 0 0 0 1 1 1970 0))
         (now (+ epoch 1800000000 -3600))
         (reset 1800000000))
    (is (multigr8::record-usage (usage-report 40 reset 10 (+ reset 86400)) now))
    (is (equal 40 (multigr8::jget (multigr8::usage-json now) "claude" "fiveHour" "percent")))
    (is (equal 10 (multigr8::jget (multigr8::usage-json now) "claude" "sevenDay" "percent")))
    ;; The same reading from another session changes nothing.
    (is (not (multigr8::record-usage (usage-report 40.2 reset) now)))
    ;; An idle session's older snapshot, lower in the same window, is stale.
    (is (not (multigr8::record-usage (usage-report 30 reset) now)))
    ;; One from a window that ended long ago, too.
    (is (not (multigr8::record-usage (usage-report 90 (- reset 18000)) now)))
    (is (multigr8::record-usage (usage-report 55 (+ reset 30)) now))
    (is (equal 55 (multigr8::jget (multigr8::usage-json now) "claude" "fiveHour" "percent")))
    ;; A report leaving out a window keeps the last one.
    (is (equal 10 (multigr8::jget (multigr8::usage-json now) "claude" "sevenDay" "percent")))
    ;; Past its reset a window is gone, and the next one starts low.
    (let ((later (+ epoch reset 60)))
      (is (null (multigr8::jget (multigr8::usage-json later) "claude" "fiveHour")))
      (is (multigr8::record-usage (usage-report 3 (+ reset 18000)) later))
      (is (equal 3 (multigr8::jget (multigr8::usage-json later) "claude" "fiveHour" "percent")))
      (is (equal (multigr8::iso-time (+ epoch reset 18000))
                 (multigr8::jget (multigr8::usage-json later) "claude" "fiveHour" "resetsAt"))))))

;; Codex's usage (multigr8-dmy.15): the rate limits of its rollout's token_count
;; event, each window named by its length; kept apart from Claude's.
(defun codex-usage-event (&rest windows)
  (multigr8::to-json
   (multigr8::obj "type" "event_msg"
                  "payload" (multigr8::obj "type" "token_count"
                                           "rate_limits" (multigr8::obj "limit_id" "codex"
                                                                        "primary" (or (first windows) :null)
                                                                        "secondary" (or (second windows) :null))))))

(test codex-usage-reports
  (let* ((epoch (encode-universal-time 0 0 0 1 1 1970 0))
         (now (+ epoch 1800000000 -3600)))
    (is (equal (list (list "sevenDay" 14 (+ epoch 1800000000)))
               (multigr8::parse-usage-report
                (codex-usage-event (multigr8::obj "used_percent" 14.0 "window_minutes" 10080 "resets_at" 1800000000))
                "codex" now)))
    ;; Both windows, the five-hour one by its length; an older Codex gives seconds to go.
    (is (equal (list (list "fiveHour" 61 (+ now 600)) (list "sevenDay" 20 (+ epoch 1800000000)))
               (multigr8::parse-usage-report
                (codex-usage-event (multigr8::obj "used_percent" 61 "window_minutes" 300 "resets_in_seconds" 600)
                                   (multigr8::obj "used_percent" 20 "window_minutes" 10080 "resets_at" 1800000000))
                "codex" now)))
    ;; A window of another length isn't one the GUI shows.
    (is (null (multigr8::parse-usage-report
               (codex-usage-event (multigr8::obj "used_percent" 5 "window_minutes" 60 "resets_at" 1800000000))
               "codex" now)))
    (is (null (multigr8::parse-usage-report "{\"type\":\"event_msg\"}" "codex" now)))
    (is (null (multigr8::parse-usage-report "not json" "codex" now)))))

(test usage-is-each-agents-own
  (let* ((multigr8::*usage* (make-hash-table :test 'equal))
         (epoch (encode-universal-time 0 0 0 1 1 1970 0))
         (reset 1800000000)
         (now (+ epoch reset -3600)))
    (is (multigr8::record-usage (usage-report 40 reset) now "claude"))
    (is (multigr8::record-usage
         (codex-usage-event (multigr8::obj "used_percent" 14 "window_minutes" 10080 "resets_at" (+ reset 86400)))
         now "codex"))
    (let ((json (multigr8::usage-json now)))
      (is (equal 40 (multigr8::jget json "claude" "fiveHour" "percent")))
      (is (equal 14 (multigr8::jget json "codex" "sevenDay" "percent")))
      (is (null (multigr8::jget json "codex" "fiveHour")) "Codex has no five-hour reading")
      (is (null (multigr8::jget json "bash")) "an agent that reported nothing isn't listed"))
    ;; Codex's reading doesn't hold Claude's queue, nor the reverse.
    (multigr8::record-usage
     (codex-usage-event (multigr8::obj "used_percent" 99 "window_minutes" 300 "resets_at" reset)) now "codex")
    (is (null (multigr8::usage-hold 90 now)) "Codex at 99% holds no Claude session")))

;; The Mission CRD declares every field the GUI writes (multigr8-rst): a real API
;; server drops or refuses the rest, as the fake one doesn't.
(defun mission-crd-text ()
  (let ((text (alexandria:read-file-into-string (asdf:system-relative-pathname "multigr8" "deploy/crd.yaml"))))
    (subseq text (search "kind: Mission" text))))

(test mission-crd-declares-the-spec
  (let* ((crd (mission-crd-text))
         (spec (multigr8::jget (multigr8::mission-object
                                "m" (multigr8::obj "brief" "b" "strategy" "backlog" "items" #("a") "n" 2
                                                   "priority" 1 "maxRunning" 2 "usageCeiling" 50
                                                   "schedule" "0 9 * * 1" "parallel" 2 "agent" "claude"
                                                   "repo" "" "base" "" "hosts" #() "size" "large"))
                               "spec")))
    (dolist (key (alexandria:hash-table-keys spec))
      (is (search (format nil "~%                ~A:" key) crd) "the CRD declares spec.~A" key))
    (let ((enum (subseq crd (search "enum: [" crd) (search "]" crd :start2 (search "enum: [" crd)))))
      (dolist (strategy multigr8::+mission-strategies+)
        (is (search strategy enum) "the CRD allows strategy ~A" strategy)))))

;; Usage ceilings (multigr8-6lz.2): above the 5-hour ceiling, nothing new starts
;; from the queue; a mission may set a lower one for itself.
(test usage-ceilings
  (let* ((multigr8::*usage* (make-hash-table :test 'equal))
         (multigr8::*usage-ceiling* 90)
         (epoch (encode-universal-time 0 0 0 1 1 1970 0))
         (reset 1800000000)
         (now (+ epoch reset -3600)))
    (is (null (multigr8::usage-hold 90 now)) "no reading, no hold")
    (multigr8::record-usage (usage-report 85 reset) now)
    (is (null (multigr8::usage-hold 90 now)))
    (is (equal 85 (car (multigr8::usage-hold 80 now))) "a lower ceiling holds")
    (multigr8::record-usage (usage-report 92 reset) now)
    (is (equal 92 (car (multigr8::usage-hold 90 now))))
    ;; The window resets: the hold ends, and EXPIRE-USAGE says so once.
    (let ((later (+ epoch reset 1)))
      (is (null (multigr8::usage-hold 90 later)))
      (is (multigr8::expire-usage later))
      (is (not (multigr8::expire-usage later)))))
  (is (= 70 (multigr8::effective-ceiling 70 90)))
  (is (= 90 (multigr8::effective-ceiling nil 90)))
  (is (= 90 (multigr8::effective-ceiling 95 90)) "a mission can't raise the global ceiling")
  (signals multigr8::bad-request (multigr8::validate-mission (multigr8::obj "brief" "b" "agent" "bash" "usageCeiling" 0)))
  (signals multigr8::bad-request (multigr8::validate-mission (multigr8::obj "brief" "b" "agent" "bash" "usageCeiling" 101)))
  (is (multigr8::validate-mission (multigr8::obj "brief" "b" "agent" "bash" "usageCeiling" 60)))
  (is (= 60 (multigr8::jget (multigr8::mission-object "m" (multigr8::obj "brief" "b" "agent" "bash" "usageCeiling" 60))
                            "spec" "usageCeiling")))
  ;; Dollar budgets are gone.
  (is (not (fboundp 'multigr8::enforce-budget)))
  (is (null (multigr8::jget (multigr8::mission-object "m" (multigr8::obj "brief" "b" "agent" "bash" "budget" 5))
                            "spec" "budget"))))

;;; Logging in once (multigr8-dfw): a login captured from the agent's own file into
;;; a Secret gr8s refreshes, and sessions given a copy with placeholders in its place.

(defparameter +claude-login-file+
  "{\"claudeAiOauth\":{\"accessToken\":\"sk-ant-oat01-REAL\",\"refreshToken\":\"sk-ant-ort01-REAL\",
    \"expiresAt\":1800000000000,\"scopes\":[\"user:inference\"],\"subscriptionType\":\"max\"}}")

(test login-files
  (multiple-value-bind (access refresh expires) (multigr8::login-file-tokens "claude" +claude-login-file+)
    (is (equal "sk-ant-oat01-REAL" access))
    (is (equal "sk-ant-ort01-REAL" refresh))
    (is (equal "1800000000000" expires)))
  (let* ((placeholder (multigr8::login-placeholder-file "claude" +claude-login-file+))
         (parsed (multigr8::parse-json placeholder)))
    (is (not (search "REAL" placeholder)))
    (is (equal "gr8s-injected" (multigr8::jget parsed "claudeAiOauth" "accessToken")))
    (is (equal "gr8s-injected" (multigr8::jget parsed "claudeAiOauth" "refreshToken")))
    ;; The rest is the real file's: when it expires, and what the account may do.
    (is (equal 1800000000000 (multigr8::jget parsed "claudeAiOauth" "expiresAt")))
    (is (equal "max" (multigr8::jget parsed "claudeAiOauth" "subscriptionType"))))
  (let* ((codex "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"access_token\":\"eyREAL\",\"refresh_token\":\"rtREAL\",\"account_id\":\"a1\"},\"last_refresh\":\"2026-11-01T00:00:00Z\"}")
         (parsed (multigr8::parse-json (multigr8::login-placeholder-file "codex" codex))))
    (is (equal "rtREAL" (nth-value 1 (multigr8::login-file-tokens "codex" codex))))
    (is (equal "gr8s-injected" (multigr8::jget parsed "tokens" "access_token")))
    (is (equal "a1" (multigr8::jget parsed "tokens" "account_id")))
    ;; Refreshed now, as far as Codex can tell, so it doesn't try at once.
    (is (string/= "2026-11-01T00:00:00Z" (multigr8::jget parsed "last_refresh"))))
  ;; A file without the tokens is no login.
  (signals multigr8::bad-request (multigr8::login-file-tokens "claude" "{}"))
  (signals multigr8::bad-request (multigr8::login-file-tokens "claude" "not json"))
  (signals multigr8::bad-request (multigr8::login-file-tokens "bash" +claude-login-file+)))

(test sessions-use-a-stored-login
  (with-config (:egress :gr8s)
    (let* ((login (list :login "claude"))
           (run (multigr8::session-gr8run "s-x" (multigr8::obj "agent" "claude") '("api.anthropic.com") (list login) nil))
           (wanted (multigr8::jget run "spec" "policy" "credentials" 0)))
      (is (equal "claude" (multigr8::jget wanted "login")))
      (is (equal "multigr8-login-claude" (multigr8::jget wanted "secretRef" "name")))
      ;; A login names its Secret and nothing else.
      (is (equal '("login" "secretRef") (sort (alexandria:hash-table-keys wanted) #'string<))))
    (let* ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude")
                                     :login (cons ".claude/.credentials.json" "{\"claudeAiOauth\":{}}")))
           (env (multigr8::jget pod "spec" "containers" 0 "env")))
      (is (equal ".claude/.credentials.json" (multigr8::jget (find-named "MULTIGR8_LOGIN_PATH" env) "value")))
      (is (equal "{\"claudeAiOauth\":{}}" (multigr8::jget (find-named "MULTIGR8_LOGIN_FILE" env) "value")))))
  (is (equal "multigr8-login-codex" (multigr8::login-secret-name "codex"))))

;; Setting credentials (multigr8-k2a): the operator writes a token once; the GUI
;; reports which are set, never their values.
(test credentials-are-set-and-listed-never-shown
  (is (equal "GitHub" (getf (multigr8::credential-kind "git-github.com") :label)))
  (is (equal "git on gitlab.example.com" (getf (multigr8::credential-kind "git-gitlab.example.com") :label)))
  (is (equal "image registry registry.example (USER:PASSWORD)" (getf (multigr8::credential-kind "registry-registry.example") :label)))
  (is (getf (multigr8::credential-kind "claude-oauth-token") :label))
  (is (null (multigr8::credential-kind "git-not a host")))
  (is (null (multigr8::credential-kind "whatever")))
  (signals multigr8::bad-request (multigr8::credential-patch "whatever" "x" "t"))
  (signals multigr8::bad-request (multigr8::credential-patch "git-github.com" "" "t"))
  (signals multigr8::bad-request (multigr8::credential-patch "git-github.com" "has space" "t"))
  (let ((patch (multigr8::credential-patch "git-github.com" "ghp_SECRET" "2026-12-01T00:00:00Z")))
    (is (equal (multigr8::base64-encode (multigr8::utf8 "ghp_SECRET")) (multigr8::jget patch "data" "git-github.com")))
    (is (equal "2026-12-01T00:00:00Z"
               (multigr8::jget patch "metadata" "annotations" "multigr8.gr8s.io/set-git-github.com"))))
  (let* ((secret (multigr8::obj "metadata" (multigr8::obj "annotations" (multigr8::obj "multigr8.gr8s.io/set-git-github.com" "2026-12-01T00:00:00Z"))
                                "data" (multigr8::obj "git-github.com" (multigr8::base64-encode (multigr8::utf8 "ghp_SECRET"))
                                                      "anthropic-api-key" (multigr8::base64-encode (multigr8::utf8 "sk-x")))))
         (listed (multigr8::credentials-from-secret secret)))
    (is (not (search "SECRET" (multigr8::to-json listed))))
    (is (not (search (multigr8::base64-encode (multigr8::utf8 "ghp_SECRET")) (multigr8::to-json listed))))
    (let ((github (find "git-github.com" (coerce listed 'list) :key (lambda (c) (multigr8::jget c "key")) :test #'equal)))
      (is (equal "GitHub" (multigr8::jget github "label")))
      (is (equal "2026-12-01T00:00:00Z" (multigr8::jget github "setAt"))))
    ;; An API key is listed as unused: subscriptions only (multigr8-qkz).
    (is (multigr8::jget (find "anthropic-api-key" (coerce listed 'list) :key (lambda (c) (multigr8::jget c "key")) :test #'equal)
                        "ignored"))))

;; SSH servers: a key gr8s's bastion logs in with, which sessions never hold, and
;; beside it what isn't secret, the server's known_hosts and which sessions get it.

(defun fake-openssh-key (cipher)
  "A private key file in openssh-key-v1 form, encrypted with CIPHER: enough to read its cipher."
  (let* ((magic (multigr8::utf8 (format nil "openssh-key-v1~C" (code-char 0))))
         (name (multigr8::utf8 cipher))
         (n (length name))
         (blob (concatenate '(vector (unsigned-byte 8)) magic
                            (vector (ldb (byte 8 24) n) (ldb (byte 8 16) n) (ldb (byte 8 8) n) (ldb (byte 8 0) n))
                            name (multigr8::utf8 "rest-of-the-key"))))
    (format nil "-----BEGIN OPENSSH PRIVATE KEY-----~%~A~%-----END OPENSSH PRIVATE KEY-----~%"
            (multigr8::base64-encode (coerce blob '(simple-array (unsigned-byte 8) (*)))))))

(defparameter *known* "build.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample")

(test ssh-servers-are-checked
  (is (equal "SSH to build.example.com" (getf (multigr8::credential-kind "ssh-build.example.com") :label)))
  (is (null (multigr8::credential-kind "ssh-*.example.com")))
  ;; Set with its known_hosts, never as a bare token.
  (signals multigr8::bad-request (multigr8::credential-patch "ssh-build.example.com" "x" "t"))
  (is (equal "none" (multigr8::openssh-key-cipher (fake-openssh-key "none"))))
  (is (equal (fake-openssh-key "none") (multigr8::check-ssh-private-key (fake-openssh-key "none"))))
  ;; Pasted with Windows line ends and no final newline, it is still the file.
  (is (equal (fake-openssh-key "none")
             (multigr8::check-ssh-private-key
              (string-right-trim '(#\Newline)
                                 (multigr8::ssh-text (fake-openssh-key "none"))))))
  (signals multigr8::bad-request (multigr8::check-ssh-private-key (fake-openssh-key "aes256-ctr")))
  (signals multigr8::bad-request (multigr8::check-ssh-private-key
                                  (format nil "-----BEGIN RSA PRIVATE KEY-----~%Proc-Type: 4,ENCRYPTED~%x~%-----END RSA PRIVATE KEY-----")))
  (signals multigr8::bad-request (multigr8::check-ssh-private-key "ssh-ed25519 AAAA public@key"))
  (signals multigr8::bad-request (multigr8::check-ssh-private-key ""))
  ;; known_hosts must name the server, on its port.
  (is (multigr8::check-known-hosts *known* "build.example.com" 22))
  (is (multigr8::check-known-hosts (format nil "# from ssh-keyscan~%other.example,build.example.com ssh-ed25519 AAAA~%")
                                   "build.example.com" 22))
  (is (multigr8::check-known-hosts "|1|c2FsdA==|aGFzaA== ssh-ed25519 AAAA" "build.example.com" 22))
  (is (multigr8::check-known-hosts "[build.example.com]:2222 ssh-ed25519 AAAA" "build.example.com" 2222))
  (signals multigr8::bad-request (multigr8::check-known-hosts *known* "build.example.com" 2222))
  (signals multigr8::bad-request (multigr8::check-known-hosts *known* "other.example.com" 22))
  (signals multigr8::bad-request (multigr8::check-known-hosts "" "build.example.com" 22))
  (signals multigr8::bad-request (multigr8::check-known-hosts "build.example.com ssh-ed25519" "build.example.com" 22))
  (is (= 22 (multigr8::check-ssh-port nil)))
  (is (= 2222 (multigr8::check-ssh-port "2222")))
  (signals multigr8::bad-request (multigr8::check-ssh-port 70000))
  (is (null (multigr8::check-ssh-user "")))
  (is (equal "deploy" (multigr8::check-ssh-user "deploy")))
  (signals multigr8::bad-request (multigr8::check-ssh-user "-oProxyCommand=x"))
  (is (null (multigr8::check-ssh-projects :null)))
  (is (equal '("web") (multigr8::check-ssh-projects #("web" "web"))))
  (signals multigr8::bad-request (multigr8::check-ssh-projects #()))
  (signals multigr8::bad-request (multigr8::check-ssh-projects #("Not A Project"))))

(test ssh-servers-are-set-and-listed-never-shown
  (let* ((key (fake-openssh-key "none"))
         (body (multigr8::obj "key" key "knownHosts" *known* "user" "deploy" "port" 22
                              "projects" #("web")))
         (patch (multigr8::ssh-server-patch "build.example.com" body "2026-12-26T00:00:00Z"))
         (settings (multigr8::jget patch "metadata" "annotations" "multigr8.gr8s.io/ssh-build.example.com")))
    (is (equal (multigr8::base64-encode (multigr8::utf8 key)) (multigr8::jget patch "data" "ssh-build.example.com")))
    (is (not (search "OPENSSH" settings)))
    ;; The key may be left out to change the rest, once one is set; not before.
    (signals multigr8::bad-request
      (multigr8::ssh-server-patch "build.example.com" (multigr8::obj "knownHosts" *known*) "t"))
    (let ((kept (multigr8::ssh-server-patch "build.example.com" (multigr8::obj "knownHosts" *known* "projects" :null)
                                            "t" :key-set t)))
      (is (null (multigr8::jget kept "data" "ssh-build.example.com"))))
    (signals multigr8::bad-request (multigr8::ssh-server-patch "*.example.com" body "t"))
    (let* ((secret (multigr8::obj "metadata" (multigr8::obj "annotations" (multigr8::jget patch "metadata" "annotations"))
                                  "data" (multigr8::jget patch "data")))
           (listed (multigr8::credentials-from-secret secret))
           (entry (aref listed 0))
           (servers (multigr8::ssh-servers-from-secret secret)))
      ;; The browser sees what it can edit, never the key.
      (is (not (search (multigr8::base64-encode (multigr8::utf8 key)) (multigr8::to-json listed))))
      (is (not (search "OPENSSH" (multigr8::to-json listed))))
      (is (equal "build.example.com" (multigr8::jget entry "ssh" "host")))
      (is (equal "deploy" (multigr8::jget entry "ssh" "user")))
      (is (equalp #("web") (multigr8::jget entry "ssh" "projects")))
      (is (equal (format nil "~A~%" *known*) (multigr8::jget entry "ssh" "knownHosts")))
      (is (= 1 (length servers)))
      (is (equal "build.example.com" (getf (first servers) :host)))
      (is (equal '("web") (getf (first servers) :projects)))
      (is (= 22 (getf (first servers) :port))))))

(test ssh-servers-go-to-the-sessions-they-are-for
  (with-config (:egress :gr8s)
    (let* ((servers (list (list :host "everyone.example.com" :key "KEY-A" :known-hosts "kh-a" :user nil
                                :port 22 :projects nil)
                          (list :host "web.example.com" :key "KEY-B" :known-hosts "kh-b" :user "deploy"
                                :port 2222 :projects '("web"))))
           (web (multigr8::ssh-credentials servers (multigr8::obj "agent" "claude" "project" "web")))
           (other (multigr8::ssh-credentials servers (multigr8::obj "agent" "claude" "project" "api")))
           (none (multigr8::ssh-credentials servers (multigr8::obj "agent" "claude"))))
      (is (equal '("ssh-everyone.example.com" "ssh-web.example.com") (mapcar (lambda (c) (getf c :key)) web)))
      (is (equal '("ssh-everyone.example.com") (mapcar (lambda (c) (getf c :key)) other)))
      (is (equal '("ssh-everyone.example.com") (mapcar (lambda (c) (getf c :key)) none)))
      (let* ((credential (second web))
             (claim (multigr8::obj "metadata" (multigr8::obj "name" "s-x" "uid" "u-1")))
             (run (multigr8::session-gr8run "s-x" (multigr8::obj "agent" "claude") '("web.example.com")
                                            (list credential) claim))
             (wanted (multigr8::jget run "spec" "policy" "credentials" 0))
             (secret (multigr8::credential-secret "s-x" credential claim)))
        ;; The Gr8Run names the Secret, never the key, in the shape gr8s's sshKey takes.
        (is (equal "sshKey" (multigr8::jget wanted "kind")))
        (is (equal "s-x-ssh-web.example.com" (multigr8::jget wanted "secretRef" "name")))
        (is (equal "ssh-privatekey" (multigr8::jget wanted "secretRef" "key")))
        (is (equal "known_hosts" (multigr8::jget wanted "knownHostsSecretRef" "key")))
        (is (equalp #("web.example.com") (multigr8::jget wanted "hosts")))
        (is (equal "deploy" (multigr8::jget wanted "user")))
        (is (equalp #(2222) (multigr8::jget wanted "ports")))
        (is (null (multigr8::jget wanted "env")))
        (is (null (multigr8::jget wanted "header")))
        (is (not (search "KEY-B" (multigr8::to-json run))))
        (is (equal (format nil "KEY-B~%") (multigr8::jget secret "stringData" "ssh-privatekey")))
        (is (equal "kh-b" (multigr8::jget secret "stringData" "known_hosts")))
        (is (null (multigr8::jget secret "stringData" "token"))))
      ;; A server left without a user is the bastion's default.
      (is (null (multigr8::jget (multigr8::gr8run-credential "s-x" (first web)) "user")))
      ;; The agent is told where it may log in.
      (is (equal "everyone.example.com:22 deploy@web.example.com:2222"
                 (multigr8::jget (first (multigr8::ssh-servers-env web)) "value")))
      (is (null (multigr8::ssh-servers-env (list (list :key "git-github.com"))))))))

(test ssh-servers-are-reachable-from-their-sessions
  (with-config (:egress :gr8s)
    (let ((multigr8::*ssh-hosts-cache*
            (cons (list (list :host "everyone.example.com" :projects nil)
                        (list :host "web.example.com" :projects '("web")))
                  (get-universal-time)))
          (multigr8::*global-hosts-cache* (cons '() (get-universal-time))))
      (let ((web (multigr8::session-hosts (multigr8::obj "agent" "claude" "project" "web")))
            (api (multigr8::session-hosts (multigr8::obj "agent" "claude" "project" "api"))))
        (is (member "everyone.example.com" web :test #'string=))
        (is (member "web.example.com" web :test #'string=))
        (is (member "everyone.example.com" api :test #'string=))
        (is (not (member "web.example.com" api :test #'string=)))))))

;; A restart writes a session's credential Secrets in place and then removes only
;; those it no longer has: never all of them first, which gr8s could read between.
(test stale-credential-secrets
  (let ((secrets (list (multigr8::obj "metadata" (multigr8::obj "name" "s-x-git-github.com"))
                       (multigr8::obj "metadata" (multigr8::obj "name" "s-x-ssh-old.example.com"))
                       (multigr8::obj "metadata" (multigr8::obj "name" "s-x-ssh-kept.example.com")))))
    (is (equal '("s-x-ssh-old.example.com")
               (multigr8::stale-credential-secrets secrets '("s-x-git-github.com" "s-x-ssh-kept.example.com"))))
    (is (null (multigr8::stale-credential-secrets secrets '("s-x-git-github.com" "s-x-ssh-old.example.com"
                                                            "s-x-ssh-kept.example.com"))))))

;; A refusal for want of a Secret this start has just written is gr8s's from before;
;; any other is said at once.
(test live-refusals
  (let ((run (multigr8::obj "status" (multigr8::obj "refused"
                                                    (vector "credentials[1]: Secret s-x-git-github.com is not in namespace agents"
                                                            "credentials[2]: no room for it")))))
    (is (equal '("credentials[2]: no room for it") (multigr8::live-refusals run '("s-x-git-github.com"))))
    (is (= 2 (length (multigr8::live-refusals run '()))))
    (is (null (multigr8::live-refusals (multigr8::obj) '("s-x-git-github.com"))))))

(test ssh-keys-have-no-stand-in
  ;; gr8s publishes stand-ins for tokens only: a session with a key isn't kept waiting for one.
  (let ((run (multigr8::obj "spec" (multigr8::obj "policy" (multigr8::obj "credentials"
                                                                        (vector (multigr8::obj "env" "GIT_TOKEN")
                                                                                (multigr8::obj "kind" "sshKey"))))
                            "status" (multigr8::obj "credentials"
                                                    (vector (multigr8::obj "index" 0 "standIn" "gr8_b" "env" "GIT_TOKEN"))))))
    (is (eq t (nth-value 1 (multigr8::gr8run-stand-in-env run)))))
  (is (eq t (nth-value 1 (multigr8::gr8run-stand-in-env
                           (multigr8::obj "spec" (multigr8::obj "policy" (multigr8::obj "credentials"
                                                                                       (vector (multigr8::obj "kind" "sshKey"))))
                                          "status" (multigr8::obj)))))))

;;; Projects (multigr8-kdw.1): each owns a namespace its sessions' agents act in.

(test project-names
  (is (equal "atgreen-cl-tuition" (multigr8::project-name-for-repo "https://github.com/atgreen/cl-tuition")))
  (is (equal "atgreen-cl-tuition" (multigr8::project-name-for-repo "https://github.com/atgreen/cl-tuition.git")))
  (is (null (multigr8::project-name-for-repo "")))
  (is (equal "mg8-atgreen-cl-tuition" (multigr8::project-namespace "atgreen-cl-tuition")))
  ;; A namespace name is at most 63 characters: a long project keeps a unique one.
  (let* ((long (make-string 70 :initial-element #\a))
         (namespace (multigr8::project-namespace long)))
    (is (<= (length namespace) 63))
    (is (string/= namespace (multigr8::project-namespace (concatenate 'string long "b")))))
  (signals multigr8::bad-request (multigr8::validate-project-name "Not Valid"))
  ;; A repository goes to the project holding it, whatever its name (multigr8-43d).
  (let ((multigr8::*projects* (make-hash-table :test 'equal)))
    (setf (gethash "dirq" multigr8::*projects*)
          (multigr8::obj "spec" (multigr8::obj "repo" "https://github.com/atgreen/dirq.git")))
    (is (equal "dirq" (multigr8::project-name-for-repo "https://git@GitHub.com/atgreen/dirq")))
    (is (equal "atgreen-other" (multigr8::project-name-for-repo "https://github.com/atgreen/other")))
    (signals multigr8::bad-request
      (multigr8::create-project (multigr8::obj "repo" "https://github.com/atgreen/dirq")))
    (is (equal "github.com/atgreen/dirq"
               (multigr8::jget (multigr8::project-json (multigr8::obj "metadata" (multigr8::obj "name" "x")
                                                                     "spec" (multigr8::obj "repo" "https://github.com/atgreen/dirq")))
                               "title")))
    ;; The same owner and name on another host is another repository, with a name of its own.
    (setf (gethash "atgreen-dirq" multigr8::*projects*) (gethash "dirq" multigr8::*projects*))
    (remhash "dirq" multigr8::*projects*)
    (is (equal "git-example-net-atgreen-dirq"
               (multigr8::project-name-for-repo "https://git.example.net/atgreen/dirq"))))
  (is (multigr8::validate-project-name "notes")))

(test project-objects
  (with-config ()
    (let* ((objects (multigr8::project-objects
                     (multigr8::obj "metadata" (multigr8::obj "name" "notes" "uid" "u-9")
                                    "spec" (multigr8::obj "repo" ""))))
           (kinds (mapcar (lambda (o) (multigr8::jget (second o) "kind")) objects)))
      (is (equal '("Namespace" "ServiceAccount" "RoleBinding" "ResourceQuota" "NetworkPolicy") kinds))
      (destructuring-bind ((ns-path namespace) (sa-path sa) (rb-path binding) (q-path quota) (np-path policy)) objects
        (declare (ignore sa-path q-path np-path))
        (is (equal "/api/v1/namespaces/mg8-notes" ns-path))
        ;; baseline: restricted refuses KubeVirt's launcher Pod (multigr8-617).
        (is (equal "baseline" (multigr8::jget namespace "metadata" "labels" "pod-security.kubernetes.io/enforce")))
        (is (equal "notes" (multigr8::jget namespace "metadata" "labels" "multigr8.gr8s.io/project")))
        ;; Gr8Runs from the sessions' namespace may act as its ServiceAccount (kdw.2).
        (is (equal "agents" (multigr8::jget namespace "metadata" "annotations" "gr8.gr8s.io/gr8runs-from")))
        ;; And says which install's it is (multigr8-ejs).
        (is (equal "agents" (multigr8::jget namespace "metadata" "labels" "multigr8.gr8s.io/install")))
        (is (equal "agent" (multigr8::jget sa "metadata" "name")))
        (is (equal "mg8-notes" (multigr8::jget sa "metadata" "namespace")))
        ;; The ServiceAccount's token is never mounted anywhere by default.
        (is (eq nil (multigr8::jget sa "automountServiceAccountToken")))
        (is (search "/namespaces/mg8-notes/rolebindings/agent" rb-path))
        (is (equal "ClusterRole" (multigr8::jget binding "roleRef" "kind")))
        (is (equal "multigr8-project-agent" (multigr8::jget binding "roleRef" "name")))
        (is (equal "agent" (multigr8::jget binding "subjects" 0 "name")))
        (is (multigr8::jget quota "spec" "hard" "pods"))
        ;; Only its own namespace and the sessions' reach its workloads; they reach
        ;; each other and DNS.
        (is (equal '("Ingress" "Egress") (coerce (multigr8::jget policy "spec" "policyTypes") 'list)))))))

(test project-crd-declares-the-spec
  (let* ((text (alexandria:read-file-into-string (asdf:system-relative-pathname "multigr8" "deploy/crd.yaml")))
         (crd (subseq text (search "kind: Project" text)))
         (spec (multigr8::jget (multigr8::project-object "notes" (multigr8::obj "title" "Notes" "repo" "https://github.com/a/b"
                                                                                 "agent" "claude" "size" "large" "image" "img"
                                                                                 "hosts" #("x.example") "archived" t))
                               "spec")))
    (dolist (key (alexandria:hash-table-keys spec))
      (is (search (format nil "~%                ~A:" key) crd) "the CRD declares spec.~A" key))))

;; Sessions act as their project's ServiceAccount (multigr8-kdw.2): through gr8s,
;; never holding its token, and told where.
(test sessions-act-in-their-project
  (with-config (:egress :gr8s)
    (let* ((spec (multigr8::obj "agent" "claude" "repo" "https://github.com/a/b" "project" "a-b"))
           (run (multigr8::session-gr8run "s-x" spec '("github.com") nil nil)))
      (is (equal "mg8-a-b" (multigr8::jget run "spec" "cluster" "namespace")))
      (is (equal "agent" (multigr8::jget run "spec" "cluster" "serviceAccount"))))
    (is (null (multigr8::jget (multigr8::session-gr8run "s-x" (multigr8::obj "agent" "bash") nil nil nil) "spec" "cluster")))
    (let* ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude" "project" "a-b")))
           (env (multigr8::jget pod "spec" "containers" 0 "env")))
      (is (equal "mg8-a-b" (multigr8::jget (find-named "MULTIGR8_KUBE_NAMESPACE" env) "value")))
      (is (equal "/home/agent/.kube/config" (multigr8::jget (find-named "KUBECONFIG" env) "value")))
      ;; No token: the ServiceAccount's is never mounted, and gr8s injects it.
      (is (eq nil (multigr8::jget pod "spec" "automountServiceAccountToken")))))
  ;; Unfenced, there is no gr8s to inject a token: the session isn't told of one.
  (with-config ()
    (is (null (find-named "MULTIGR8_KUBE_NAMESPACE"
                          (multigr8::jget (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude" "project" "a-b"))
                                          "spec" "containers" 0 "env"))))))

;; Sessions start from an image (multigr8-kdw.4): their own, else their project's
;; default, else the GUI's; the Pod's digest is kept.
(test session-images
  (with-config (:image "ghcr.io/atgreen/multigr8-agent:latest")
    (let ((multigr8::*projects* (make-hash-table :test 'equal)))
      (setf (gethash "a-b" multigr8::*projects*)
            (multigr8::obj "metadata" (multigr8::obj "name" "a-b") "spec" (multigr8::obj "image" "registry.example/a-b/dev:3")))
      (is (equal "registry.example/own:1" (multigr8::session-image (multigr8::obj "image" "registry.example/own:1" "project" "a-b"))))
      (is (equal "registry.example/a-b/dev:3" (multigr8::session-image (multigr8::obj "project" "a-b"))))
      (is (equal "ghcr.io/atgreen/multigr8-agent:latest" (multigr8::session-image (multigr8::obj "project" "other"))))
      (let ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash" "project" "a-b"))))
        (is (equal "registry.example/a-b/dev:3" (multigr8::jget pod "spec" "containers" 0 "image")))
        (is (equal "registry.example/a-b/dev:3" (multigr8::jget pod "spec" "initContainers" 0 "image"))))))
  (with-config (:toolkit "tk")
    (is (equal "registry.fedoraproject.org/fedora-toolbox:44" (multigr8::session-image (multigr8::obj)))))
  (with-config ()
    (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "bash" "image" "has space:1")))
    (is (multigr8::validate-spec (multigr8::obj "agent" "bash" "image" "registry.example.net:30500/x/y@sha256:abc"))))
  (is (equal "registry.example/x@sha256:0123"
             (multigr8::pod-image-digest
              (multigr8::obj "status" (multigr8::obj "containerStatuses"
                                                     (vector (multigr8::obj "name" "agent" "imageID" "docker-pullable://registry.example/x@sha256:0123")))))))
  (is (null (multigr8::pod-image-digest (multigr8::obj "status" (multigr8::obj))))))

(test refuse-label
  ;; As gr8 makes it: the first 16 hex digits of the lowercased host's SHA-256.
  (is (string= "gr8s.io/refuse-a4aa2ac280bb8d1a" (multigr8::refuse-label "PyPI.org"))))

(test github-paths
  (is (equal "a/b" (multigr8::github-repo-path "https://github.com/a/b.git")))
  (is (equal "a/b" (multigr8::github-repo-path "https://github.com/a/b/")))
  (is (null (multigr8::github-repo-path "https://gitlab.com/a/b")))
  (is (null (multigr8::github-repo-path "https://github.com/a"))))

;;; State

(defun record (&key (phase "Running") (agent "claude") hook approvals activity (desired "running"))
  (multigr8::make-session
   :name "s-x"
   :claim (multigr8::obj "metadata" (multigr8::obj "name" "s-x"
                                                   "annotations" (multigr8::obj "multigr8.gr8s.io/agent" agent
                                                                                "multigr8.gr8s.io/desired" desired)))
   :pod (and phase (multigr8::obj "status" (multigr8::obj "phase" phase)))
   :hook-state hook :approvals approvals :activity activity))

(test projects-come-from-repositories
  ;; A project is a repository; nothing to create (multigr8-bl1.1).
  (is (string= "atgreen/gr8s" (multigr8::repo-project "https://github.com/atgreen/gr8s")))
  (is (string= "atgreen/gr8s" (multigr8::repo-project "https://github.com/atgreen/gr8s.git/")))
  (is (string= "team/tools" (multigr8::repo-project "https://gitlab.example.com/group/team/tools.git")))
  (is (null (multigr8::repo-project "")))
  (is (null (multigr8::repo-project "https://example.com/"))))

(test sessions-carry-mission-project-and-tags
  (with-config ()
    (let* ((claim (multigr8::build-claim "s-x" (multigr8::obj "agent" "claude" "repo" "https://github.com/a/b"
                                                             "mission" "flaky-tests" "tags" (vector "flaky" "raft"))))
           (record (multigr8::make-session :name "s-x" :claim claim))
           (json (multigr8::session-json record)))
      (is (string= "flaky-tests" (multigr8::label claim "multigr8.gr8s.io/mission")))
      (is (string= "flaky-tests" (multigr8::jget json "mission")))
      (is (string= "a/b" (multigr8::jget json "project")))
      (is (equalp #("flaky" "raft") (multigr8::jget json "tags"))))
    ;; Without them: no label, and nulls and an empty list in the JSON.
    (let* ((claim (multigr8::build-claim "s-y" (multigr8::obj "agent" "bash")))
           (json (multigr8::session-json (multigr8::make-session :name "s-y" :claim claim))))
      (is (null (multigr8::label claim "multigr8.gr8s.io/mission")))
      ;; jget reads JSON null as NIL.
      (is (eq :null (gethash "mission" json)))
      (is (eq :null (gethash "project" json)))
      (is (equalp #() (multigr8::jget json "tags"))))))

(test missions-are-checked-and-built
  (with-config ()
    (let ((object (multigr8::mission-object
                   "fix-flaky-x1y2z"
                   (multigr8::validate-mission
                    (multigr8::obj "brief" "Fix the flaky tests" "strategy" "parallel"
                                   "items" (vector "raft" "wal") "agent" "claude"
                                   "repo" "https://github.com/a/b" "hosts" (vector "pypi.org"))))))
      (is (string= "Mission" (multigr8::jget object "kind")))
      (is (string= "fix-flaky-x1y2z" (multigr8::jget object "metadata" "name")))
      (is (equalp #("raft" "wal") (multigr8::jget object "spec" "items")))
      (is (string= "parallel" (multigr8::jget object "spec" "strategy"))))
    ;; What the dialog could get wrong is refused before anything is made.
    (dolist (bad (list (multigr8::obj "brief" "" "agent" "claude")
                       (multigr8::obj "brief" "x" "agent" "claude" "strategy" "sometimes")
                       (multigr8::obj "brief" "x" "agent" "claude" "strategy" "parallel" "items" #())
                       (multigr8::obj "brief" "x" "agent" "claude" "strategy" "bestOf" "n" 50)
                       (multigr8::obj "brief" "x" "agent" "nobody")
                       (multigr8::obj "brief" "x" "agent" "claude" "repo" "file:///etc")
                       (multigr8::obj "brief" "x" "agent" "claude" "strategy" "parallel"
                                      "items" (coerce (loop repeat 201 collect "i") 'vector))))
      (signals multigr8::bad-request (multigr8::validate-mission bad)))))

(test github-issues-become-items
  (is (string= "https://api.github.com/repos/a/b/issues?state=open&per_page=100&labels=flaky"
               (multigr8::github-issues-url "a/b" "flaky")))
  (is (null (multigr8::github-issues-url "not a repo" "")))
  ;; Pull requests come back from the issues API too; they aren't items.
  (is (equal '("#12 Raft election flakes" "#7 WAL replay")
             (multigr8::github-issue-items
              (multigr8::parse-json "[{\"number\":12,\"title\":\"Raft election flakes\"},
                                      {\"number\":9,\"title\":\"A PR\",\"pull_request\":{}},
                                      {\"number\":7,\"title\":\"WAL replay\"}]")))))

(test tags-are-short-slugs
  (is (equal '("flaky" "raft-2") (multigr8::validate-tags (vector "Flaky" " raft-2 " "flaky"))))
  (is (null (multigr8::validate-tags #())))
  (dolist (bad (list (vector "two words") (vector "") (vector (make-string 33 :initial-element #\a))
                     (coerce (loop for i below 11 collect (format nil "t~D" i)) 'vector) "flaky"))
    (signals multigr8::bad-request (multigr8::validate-tags bad))))

(test live-lines-from-tool-calls
  ;; What a session is doing, from Claude Code's PreToolUse event (multigr8-3wz.1).
  (flet ((line (json) (multigr8::doing-line (multigr8::parse-json json))))
    (is (string= "$ npm test" (line "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"npm test\\nnpm run lint\"}}")))
    (is (string= "editing src/state.lisp" (line "{\"tool_name\":\"Edit\",\"tool_input\":{\"file_path\":\"/home/agent/work/src/state.lisp\"}}")))
    (is (string= "writing NOTES.md" (line "{\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/home/agent/work/NOTES.md\"}}")))
    (is (string= "reading /etc/hosts" (line "{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"/etc/hosts\"}}")))
    (is (string= "fetching docs.python.org" (line "{\"tool_name\":\"WebFetch\",\"tool_input\":{\"url\":\"https://docs.python.org/3/library/\"}}")))
    (is (string= "searching for raft election" (line "{\"tool_name\":\"WebSearch\",\"tool_input\":{\"query\":\"raft election\"}}")))
    (is (string= "grep TODO" (line "{\"tool_name\":\"Grep\",\"tool_input\":{\"pattern\":\"TODO\"}}")))
    (is (string= "TodoWrite" (line "{\"tool_name\":\"TodoWrite\",\"tool_input\":{}}")))
    (is (<= (length (line (format nil "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"~A\"}}"
                                  (make-string 300 :initial-element #\x))))
            80))
    (is (null (line "{}")))
    (is (null (multigr8::doing-line nil)))))

(test live-lines-reach-browsers-at-most-once-a-second
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (subscriber (multigr8::subscribe)))
      (unwind-protect
           (let ((record (record :hook "working")))
             (setf (gethash "s-x" multigr8::*sessions*) record)
             (flet ((doing (command)
                      (multigr8::record-doing "s-x" (format nil "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"~A\"}}" command)))
                    (messages () (loop for m = (multigr8::next-message subscriber 0) while m collect m)))
               (doing "make")
               (is (string= "$ make" (multigr8::jget (multigr8::session-json record) "doing")))
               (is (= 1 (length (messages))))
               ;; A second within the second waits for the next flush.
               (doing "make test")
               (is (null (messages)))
               (is (string= "$ make test" (multigr8::session-doing record)))
               (setf (multigr8::session-doing-published record) 0)
               (multigr8::flush-live-lines)
               (is (some (lambda (m) (search "$ make test" m)) (messages)))))
        (multigr8::unsubscribe subscriber)))))

(test screens-are-kept-capped-and-give-a-last-line
  ;; What a session's own process pushes of its screen (multigr8-3wz.2).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
      (let ((record (record :agent "bash")))
        (setf (gethash "s-x" multigr8::*sessions*) record)
        (multigr8::record-screen "s-x" (format nil "$ make~%building...~%  ~%~%"))
        (is (search "building..." (multigr8::session-screen record)))
        (is (string= "building..." (multigr8::jget (multigr8::session-json record) "lastLine")))
        (is (integerp (multigr8::session-screen-time record)))
        ;; Capped: the last lines, each cut short, however much is posted.
        (multigr8::record-screen "s-x" (with-output-to-string (s)
                                         (dotimes (i 500) (format s "line ~D ~A~%" i (make-string 400 :initial-element #\x)))))
        (let ((lines (multigr8::split-lines (multigr8::session-screen record))))
          (is (<= (length lines) multigr8::+screen-lines+))
          (is (every (lambda (line) (<= (length line) multigr8::+screen-columns+)) lines))
          (is (search "line 499" (car (last lines)))))))))

(test stuck-sessions
  ;; A working session that hasn't moved in a while, or loops (multigr8-3wz.4).
  (let ((multigr8::*stuck-seconds* 600))
    (let ((now (get-universal-time)))
      (flet ((with-times (record &key screen doing hook)
               (setf (multigr8::session-screen-time record) (and screen (- now screen))
                     (multigr8::session-doing-time record) (and doing (- now doing))
                     (multigr8::session-hook-time record) (and hook (- now hook)))
               record))
        (is (string= "stuck" (multigr8::session-state (with-times (record :hook "working") :screen 700 :hook 900))))
        (is (string= "working" (multigr8::session-state (with-times (record :hook "working") :screen 30 :hook 900))))
        (is (string= "working" (multigr8::session-state (with-times (record :hook "working") :screen 700 :doing 20))))
        ;; Waiting for the user is needing them, not being stuck.
        (is (string= "needs-you" (multigr8::session-state (with-times (record :hook "needs-input") :screen 900 :hook 900))))
        ;; Nothing heard at all: not judged.
        (is (string= "working" (multigr8::session-state (record :hook "working"))))))
    ;; The same two screens over and over: a loop, however recent.
    (with-config ()
      (let ((multigr8::*sessions* (make-hash-table :test 'equal))
            (record (record :hook "working")))
        (setf (gethash "s-x" multigr8::*sessions*) record)
        (loop repeat 4 do (multigr8::record-screen "s-x" "retrying...") (multigr8::record-screen "s-x" "error: timeout"))
        (is (string= "stuck" (multigr8::session-state record)))
        (multigr8::record-screen "s-x" "tests passed")
        (is (string= "working" (multigr8::session-state record)))
        ;; A screen pushed again unchanged is no progress.
        (setf (multigr8::session-screen-time record) (- (get-universal-time) 900))
        (multigr8::record-screen "s-x" "tests passed")
        (is (< (multigr8::session-screen-time record) (- (get-universal-time) 800)))))))

(test timelines
  ;; One time-ordered list per session (multigr8-3wz.3).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (record (record :hook "working")))
      (setf (gethash "s-x" multigr8::*sessions*) record)
      (multigr8::changed record)
      (multigr8::record-doing "s-x" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"make\"}}")
      (multigr8::record-hook "s-x" "needs-input" "Claude needs your permission to use Bash")
      (let* ((timeline (coerce (multigr8::session-timeline "s-x") 'list))
             (kinds (mapcar (lambda (e) (multigr8::jget e "kind")) timeline))
             (texts (mapcar (lambda (e) (multigr8::jget e "text")) timeline)))
        (is (equal '("tool" "hook" "state") kinds))
        (is (string= "$ make" (first texts)))
        (is (search "needs-input" (second texts)))
        (is (string= "working → needs-you" (third texts)))
        ;; When it began to need you, for the inbox's order.
        (is (stringp (multigr8::jget (multigr8::session-json record) "since")))
        (is (every (lambda (e) (stringp (multigr8::jget e "time"))) timeline)))
      ;; Capped, newest kept.
      (dotimes (i 300)
        (multigr8::timeline-add record "tool" (format nil "step ~D" i)))
      (is (<= (length (multigr8::session-events record)) multigr8::+timeline-limit+))
      (is (string= "step 299" (multigr8::jget (aref (multigr8::session-timeline "s-x") (1- (length (multigr8::session-timeline "s-x")))) "text"))))))

(test input-for-a-session
  ;; What may be typed into a session from the GUI (multigr8-eco.1).
  (is (string= "yes, go ahead" (multigr8::validate-input "yes, go ahead")))
  (is (string= (format nil "line one~%line two") (multigr8::validate-input (format nil "line one~%line two"))))
  ;; Nothing but Enter is a nudge.
  (is (string= "" (multigr8::validate-input "" :enter t)))
  (dolist (bad (list "" (make-string 5000 :initial-element #\a) (format nil "~C[31m" (code-char 27))
                     (string (code-char 3)) 42))
    (signals multigr8::bad-request (multigr8::validate-input bad))))

(test missions-a-session-may-move-to
  (is (string= "flaky-tests" (multigr8::validate-mission-name "flaky-tests")))
  (is (string= "" (multigr8::validate-mission-name "")))
  (dolist (bad (list "Flaky Tests" "-x" (make-string 64 :initial-element #\a) 7))
    (signals multigr8::bad-request (multigr8::validate-mission-name bad))))

(test review-summaries
  ;; What a finished session changed, from the summary script (multigr8-5co.1).
  (let ((summary (multigr8::parse-summary (format nil "branch multigr8/fix-raft~%commits 2~%upstream 1~%file 10	2	src/raft.lisp~%file -	-	assets/logo.png~%file 3	0	tests/raft-test.lisp~%new NOTES.md~%"))))
    (is (string= "multigr8/fix-raft" (multigr8::jget summary "branch")))
    (is (= 2 (multigr8::jget summary "commits")))
    (is (= 1 (multigr8::jget summary "unpushed")))
    (is (eq t (multigr8::jget summary "pushed")))
    (is (= 13 (multigr8::jget summary "insertions")))
    (is (= 2 (multigr8::jget summary "deletions")))
    (is (equal '("src/raft.lisp" "assets/logo.png" "tests/raft-test.lisp" "NOTES.md")
               (map 'list (lambda (f) (multigr8::jget f "path")) (multigr8::jget summary "files")))))
  ;; Never pushed: no upstream.
  (let ((summary (multigr8::parse-summary (format nil "branch b~%commits 0~%upstream none~%"))))
    (is (eq nil (multigr8::jget summary "pushed")))
    (is (= 0 (length (multigr8::jget summary "files")))))
  ;; What a push would send, and where, without credentials (multigr8-tpo).
  (let ((summary (multigr8::parse-summary (format nil "branch b~%commits 2~%upstream none~%remote https://x:tok@github.com/a/b.git~%"))))
    (is (= 2 (multigr8::jget summary "toPush")))
    (is (string= "https://github.com/a/b.git" (multigr8::jget summary "remote"))))
  (is (= 1 (multigr8::jget (multigr8::parse-summary (format nil "branch b~%commits 4~%upstream 1~%")) "toPush")))
  (is (= 0 (multigr8::jget (multigr8::parse-summary (format nil "nogit~%")) "toPush")))
  (is (null (multigr8::public-remote "none")))
  (is (string= "git@github.com:a/b.git" (multigr8::public-remote "git@github.com:a/b.git")))
  (is (string= "https://github.com/a@b/c" (multigr8::public-remote "https://github.com/a@b/c")))
  ;; A workspace without Git says so, rather than failing (multigr8-4bv).
  (is (eq t (multigr8::jget (multigr8::parse-summary (format nil "branch b~%commits 0~%")) "git")))
  (is (eq nil (multigr8::jget (multigr8::parse-summary (format nil "nogit~%")) "git")))
  (let ((sections (multigr8::split-sections (format nil "@@nogit~%@@files~%life.c~%Makefile"))))
    (is (stringp (gethash "nogit" sections)))
    (is (string= (format nil "life.c~%Makefile") (multigr8::jget sections "files")))))

(test checks
  ;; The repository's own check, from the check script's output (multigr8-5co.2).
  (multiple-value-bind (status output) (multigr8::parse-check-output (format nil "running...~%3 tests failed~%@@exit 1~%"))
    (is (string= "failed" status))
    (is (string= (format nil "running...~%3 tests failed") output)))
  (is (string= "passed" (multigr8::parse-check-output (format nil "ok~%@@exit 0~%"))))
  (is (string= "none" (multigr8::parse-check-output (format nil "@@none~%"))))
  ;; GitHub's, from the combined status and the check runs of the pushed head.
  (flet ((verdict (status runs) (multigr8::github-verdict (multigr8::parse-json status) (multigr8::parse-json runs))))
    (is (string= "passed" (verdict "{\"state\":\"success\",\"total_count\":1}"
                                   "{\"check_runs\":[{\"status\":\"completed\",\"conclusion\":\"success\"}]}")))
    (is (string= "failed" (verdict "{\"state\":\"success\",\"total_count\":1}"
                                   "{\"check_runs\":[{\"status\":\"completed\",\"conclusion\":\"failure\"}]}")))
    (is (string= "pending" (verdict "{\"state\":\"pending\",\"total_count\":0}"
                                    "{\"check_runs\":[{\"status\":\"in_progress\",\"conclusion\":null}]}")))
    (is (string= "failed" (verdict "{\"state\":\"failure\",\"total_count\":2}" "{\"check_runs\":[]}")))
    (is (string= "none" (verdict "{\"state\":\"pending\",\"total_count\":0}" "{\"check_runs\":[]}")))
    (is (string= "passed" (verdict "{\"state\":\"pending\",\"total_count\":0}"
                                   "{\"check_runs\":[{\"status\":\"completed\",\"conclusion\":\"skipped\"},{\"status\":\"completed\",\"conclusion\":\"success\"}]}")))))

(test pull-requests
  ;; What the GUI asks GitHub for (multigr8-5co.3).
  (let ((request (multigr8::pr-request "Fix the raft flake" "multigr8/fix-raft" "main"
                                       "Find why the election test flakes."
                                       (multigr8::parse-summary (format nil "branch multigr8/fix-raft~%commits 2~%upstream 0~%file 10	2	src/raft.lisp~%")))))
    (is (string= "Fix the raft flake" (multigr8::jget request "title")))
    (is (string= "multigr8/fix-raft" (multigr8::jget request "head")))
    (is (string= "main" (multigr8::jget request "base")))
    (is (search "Find why the election test flakes." (multigr8::jget request "body")))
    (is (search "src/raft.lisp" (multigr8::jget request "body"))))
  (is (string= "squash" (multigr8::jget (multigr8::merge-request) "merge_method")))
  ;; Merging waits for checks that passed: GitHub's, and the session's own unless never run.
  (is (multigr8::checks-allow-merge-p (multigr8::obj "local" (multigr8::obj "status" "passed") "github" (multigr8::obj "status" "passed"))))
  (is (multigr8::checks-allow-merge-p (multigr8::obj "local" (multigr8::obj "status" "not run") "github" (multigr8::obj "status" "passed"))))
  (is (not (multigr8::checks-allow-merge-p (multigr8::obj "local" (multigr8::obj "status" "failed") "github" (multigr8::obj "status" "passed")))))
  (is (not (multigr8::checks-allow-merge-p (multigr8::obj "local" (multigr8::obj "status" "passed") "github" (multigr8::obj "status" "pending")))))
  (is (not (multigr8::checks-allow-merge-p (multigr8::obj "local" (multigr8::obj "status" "none") "github" (multigr8::obj "status" "none"))))))

(test discarded-sessions-go-after-a-grace-period
  ;; Best of N: the ones not kept are stopped, and deleted a while later (multigr8-5co.4).
  (let ((now (get-universal-time))
        (multigr8::*discard-seconds* 3600))
    (flet ((claim (discarded)
             (multigr8::obj "metadata" (multigr8::obj "name" "s-x" "annotations"
                                                      (if discarded
                                                          (multigr8::obj "multigr8.gr8s.io/discarded" (multigr8::iso-time discarded))
                                                          (multigr8::obj))))))
      (is (multigr8::discard-due-p (claim (- now 7200)) now))
      (is (not (multigr8::discard-due-p (claim (- now 60)) now)))
      (is (not (multigr8::discard-due-p (claim nil) now))))))

(test overlaps-between-sessions
  ;; Files two sessions in flight both changed (multigr8-5co.5).
  (let ((changed '(("s-a" "src/raft.lisp" "README.md") ("s-b" "src/raft.lisp" "src/wal.lisp")
                   ("s-c" "src/wal.lisp") ("s-d" "docs/x.md"))))
    (is (equal '(("s-b" "src/raft.lisp")) (multigr8::overlaps-with "s-a" changed)))
    (is (equal '(("s-a" "src/raft.lisp") ("s-c" "src/wal.lisp")) (multigr8::overlaps-with "s-b" changed)))
    (is (null (multigr8::overlaps-with "s-d" changed)))))

(test pipelines
  ;; A plan session, then one session per item of its plan (multigr8-str.1).
  (is (equal '("Add the schema" "Write the migration" "Backfill old rows")
             (multigr8::parse-plan-items (format nil "# Plan~%~%Some words.~%~%- Add the schema~%* Write the migration~%3. Backfill old rows~%  ~%"))))
  (is (null (multigr8::parse-plan-items (format nil "I couldn't make a plan.~%"))))
  (is (= 200 (length (multigr8::parse-plan-items (format nil "~{- item ~D~%~}" (loop for i below 300 collect i))))))
  (flet ((mission (status)
           (multigr8::obj "metadata" (multigr8::obj "name" "db-move")
                          "spec" (multigr8::obj "brief" "Move to Postgres." "strategy" "pipeline")
                          "status" status)))
    (let ((before (multigr8::mission-sessions (mission (multigr8::obj)))))
      (is (equal '("s-db-move-plan") (mapcar #'car before)))
      (is (search ".multigr8/plan.md" (multigr8::jget (cdr (first before)) "prompt"))))
    (let ((after (multigr8::mission-sessions (mission (multigr8::obj "plan" #("Add the schema" "Backfill"))))))
      (is (equal '("s-db-move-plan" "s-db-move-1" "s-db-move-2") (mapcar #'car after)))
      (is (equal "Backfill" (multigr8::jget (cdr (third after)) "title")))
      (is (search "Your part: Backfill" (multigr8::jget (cdr (third after)) "prompt")))))
  (is (multigr8::validate-mission (multigr8::obj "brief" "Move to Postgres." "strategy" "pipeline" "agent" "claude"))))

(test queue-order-and-caps
  ;; Higher priority first, then oldest; a mission at its cap waits (multigr8-str.2).
  (flet ((claim (name created mission)
           (multigr8::obj "metadata" (multigr8::obj "name" name "annotations"
                                                    (multigr8::obj "multigr8.gr8s.io/created" created
                                                                   "multigr8.gr8s.io/mission" mission)))))
    (let ((claims (list (claim "a" "2026-01-01T00:00:01Z" "low") (claim "b" "2026-01-01T00:00:02Z" "high")
                        (claim "c" "2026-01-01T00:00:00Z" "low") (claim "d" "2026-01-01T00:00:03Z" "high")))
          (priority (lambda (mission) (if (equal mission "high") 5 0))))
      (is (equal '("b" "d" "c" "a")
                 (mapcar #'multigr8::object-name (multigr8::queue-order claims priority))))))
  (is (multigr8::under-cap-p nil 50))
  (is (multigr8::under-cap-p 3 2))
  (is (not (multigr8::under-cap-p 3 3)))
  (is (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "solo" "agent" "claude" "priority" 5 "maxRunning" 3)))
  (signals multigr8::bad-request
    (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "solo" "agent" "claude" "maxRunning" 0)))
  (signals multigr8::bad-request
    (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "solo" "agent" "claude" "priority" "high"))))

(test backlogs
  ;; K at a time through a list; a failure retried once, then parked (multigr8-str.3).
  (multiple-value-bind (stops retried parked)
      (multigr8::backlog-step "fix" '(("s-fix-1" . "finished") ("s-fix-2" . "working") ("s-fix-3" . "failed")
                                      ("s-fix-4" . "failed") ("s-fix-4-r" . "failed") ("s-fix-5" . "queued"))
                              '(4) '())
    (is (equal '("s-fix-1" "s-fix-3" "s-fix-4" "s-fix-4-r") (sort (copy-list stops) #'string<)))
    (is (equal '(3 4) (sort (copy-list retried) #'<)))
    (is (equal '(4) parked)))
  (flet ((mission (status)
           (multigr8::obj "metadata" (multigr8::obj "name" "fix")
                          "spec" (multigr8::obj "brief" "Fix it." "strategy" "backlog" "parallel" 2
                                                "items" #("a" "b" "c"))
                          "status" status)))
    (is (equal '("s-fix-1" "s-fix-2" "s-fix-3") (mapcar #'car (multigr8::mission-sessions (mission (multigr8::obj))))))
    (let ((with-retry (multigr8::mission-sessions (mission (multigr8::obj "retried" #(2))))))
      (is (equal "s-fix-2-r" (car (fourth with-retry))))
      (is (search "b" (multigr8::jget (cdr (fourth with-retry)) "title")))))
  (is (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "backlog" "agent" "claude" "items" #("a") "parallel" 2)))
  (signals multigr8::bad-request
    (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "backlog" "agent" "claude" "items" #()))))

(test scheduled-missions
  ;; Cron, in UTC, and a dated run of the mission each time (multigr8-str.4).
  (flet ((at (string) (multigr8::parse-iso-time string))
         (next (cron from) (let ((n (multigr8::cron-next (multigr8::parse-cron cron) (multigr8::parse-iso-time from))))
                             (and n (multigr8::iso-time n)))))
    (is (equal "2026-12-02T09:30:00Z" (next "30 9 * * *" "2026-12-01T09:30:00Z")))
    (is (equal "2026-12-01T09:45:00Z" (next "*/15 * * * *" "2026-12-01T09:31:10Z")))
    (is (equal "2026-12-07T09:00:00Z" (next "0 9 * * 1-5" "2026-12-04T10:00:00Z")))
    (is (equal "2026-12-05T00:00:00Z" (next "0 0 * * 0,6" "2026-12-04T10:00:00Z")))
    (is (equal "2027-01-01T00:00:00Z" (next "0 0 1 1 *" "2026-12-04T10:00:00Z")))
    (is (null (multigr8::parse-cron "61 * * * *")))
    (is (null (multigr8::parse-cron "every day")))
    (flet ((mission (status)
             (multigr8::obj "metadata" (multigr8::obj "name" "nightly" "creationTimestamp" "2026-12-01T09:00:00Z")
                            "spec" (multigr8::obj "brief" "Update the deps." "strategy" "solo" "schedule" "30 9 * * *")
                            "status" status)))
      (is (equal "20261201-0930" (multigr8::mission-run-due (mission (multigr8::obj)) (at "2026-12-01T09:31:00Z"))))
      (is (null (multigr8::mission-run-due (mission (multigr8::obj)) (at "2026-12-01T09:29:00Z"))))
      (is (null (multigr8::mission-run-due (mission (multigr8::obj "lastRun" "2026-12-01T09:30:00Z")) (at "2026-12-01T12:00:00Z"))))
      (is (null (multigr8::mission-sessions (mission (multigr8::obj)))))
      (let ((made (multigr8::mission-sessions (mission (multigr8::obj "runs" #("20261201-0930" "20261202-0930"))))))
        (is (equal '("s-nightly-20261201-0930" "s-nightly-20261202-0930") (mapcar #'car made)))
        (is (search "20261202-0930" (multigr8::jget (cdr (second made)) "title"))))))
  (signals multigr8::bad-request
    (multigr8::validate-mission (multigr8::obj "brief" "x" "strategy" "solo" "agent" "claude" "schedule" "nightly"))))

(test spend
  ;; What an agent reports it spent, and a mission's sum (multigr8-666.1).
  (let ((spend (multigr8::parse-spend-report
                "{\"model\":{\"display_name\":\"Opus\"},\"cost\":{\"total_cost_usd\":0.4012},\"context_window\":{\"total_input_tokens\":12000,\"total_output_tokens\":3400}}")))
    (is (< (abs (- 0.4012d0 (multigr8::jget spend "usd"))) 1d-6))
    (is (= 12000 (multigr8::jget spend "input")))
    (is (= 3400 (multigr8::jget spend "output"))))
  (is (= 1.5d0 (multigr8::jget (multigr8::parse-spend-report "{\"cost\":{\"total_cost_usd\":1.5}}") "usd")))
  (is (null (multigr8::parse-spend-report "{\"cost\":{}}")))
  (is (null (multigr8::parse-spend-report "not json")))
  (is (null (multigr8::parse-spend-report "{\"cost\":{\"total_cost_usd\":-3}}")))
  (is (< (abs (- 0.75d0 (multigr8::sum-spend (list (multigr8::obj "usd" 0.4d0 "input" 10 "output" 1)
                                                   nil
                                                   (multigr8::obj "usd" 0.35d0 "input" 5 "output" 2)))))
         1d-9)))

(test capacity
  ;; Nodes, what is free on them, and where a session fits (multigr8-666.3).
  (is (= 1/2 (multigr8::parse-quantity "500m")))
  (is (= 16 (multigr8::parse-quantity "16")))
  (is (= (* 1024 1024 1024) (multigr8::parse-quantity "1Gi")))
  (is (= (* 512 1024 1024) (multigr8::parse-quantity "512Mi")))
  (is (= 2000000000 (multigr8::parse-quantity "2G")))
  (is (= 33090543616 (multigr8::parse-quantity "33090543616")))
  (is (null (multigr8::parse-quantity "lots")))
  (flet ((node (name cpu memory &key (ready "True") labels)
           (multigr8::obj "metadata" (multigr8::obj "name" name "labels" (or labels (multigr8::obj)))
                          "status" (multigr8::obj "allocatable" (if cpu (multigr8::obj "cpu" cpu "memory" memory) (multigr8::obj))
                                                  "conditions" (vector (multigr8::obj "type" "Ready" "status" ready)))))
         (pod (name node cpu memory &key (phase "Running") session)
           (multigr8::obj "metadata" (multigr8::obj "name" name "labels" (if session (multigr8::obj "multigr8.gr8s.io/session" session) (multigr8::obj)))
                          "spec" (multigr8::obj "nodeName" node
                                                "containers" (vector (multigr8::obj "resources" (multigr8::obj "requests" (multigr8::obj "cpu" cpu "memory" memory)))))
                          "status" (multigr8::obj "phase" phase))))
    (let ((capacity (multigr8::node-capacity
                     (list (node "big" "16" "32Gi" :labels (multigr8::obj "size" "big"))
                           (node "small" "2" "4Gi")
                           (node "browser" nil nil :ready "False"))
                     (list (pod "a" "small" "500m" "1Gi" :session "s-a") (pod "b" "small" "1" "1Gi")
                           (pod "done" "small" "1" "1Gi" :phase "Succeeded") (pod "c" "big" "4" "8Gi")))))
      (is (equal '("big" "small" "browser") (mapcar (lambda (n) (multigr8::jget n "name")) capacity)))
      (let ((small (second capacity)))
        (is (= 1/2 (multigr8::jget small "freeCpu")))
        (is (= (* 2 1024 1024 1024) (multigr8::jget small "freeMemory")))
        (is (equal '("s-a") (coerce (multigr8::jget small "sessions") 'list))))
      (is (equal "small" (multigr8::fit-node capacity 1/2 (* 1024 1024 1024) nil)))
      (is (equal "big" (multigr8::fit-node capacity 4 (* 8 1024 1024 1024) nil)))
      (is (null (multigr8::fit-node capacity 13 1 nil)))
      (is (null (multigr8::fit-node capacity 1/2 1 (multigr8::obj "size" "huge"))))
      (is (equal "big" (multigr8::fit-node capacity 1/2 1 (multigr8::obj "size" "big")))))))

(test health
  ;; The GUI's own health, and when to raise an alert (multigr8-666.4).
  (is (= 3 (multigr8::count-since '(100 150 159 30) 99)))
  (let ((fine (multigr8::obj "hookRefusedPerMinute" 3 "heapUsed" 100 "heapSize" 1000
                             "watches" (vector (multigr8::obj "path" "/pods" "lag" 50)))))
    (is (null (multigr8::health-alerts fine 30 600))))
  (let ((bad (multigr8::obj "hookRefusedPerMinute" 45 "heapUsed" 950 "heapSize" 1000
                            "watches" (vector (multigr8::obj "path" "/pods" "lag" 50)
                                              (multigr8::obj "path" "/claims" "lag" 900)))))
    (is (equal '("hooks" "memory" "watch /claims") (mapcar #'car (multigr8::health-alerts bad 30 600))))))

(test spend-per-day
  ;; A daily ledger of what agents report spending (multigr8-666.5).
  (is (= 0.25d0 (multigr8::spend-delta 0.5d0 0.75d0)))
  (is (= 0.75d0 (multigr8::spend-delta nil 0.75d0)))
  (is (= 0.1d0 (multigr8::spend-delta 2d0 0.1d0)))     ; the agent started over
  (let ((ledger (make-hash-table :test 'equal))
        (before-midnight (multigr8::parse-iso-time "2026-12-01T23:59:30Z"))
        (after-midnight (multigr8::parse-iso-time "2026-12-02T00:00:30Z")))
    (multigr8::ledger-add ledger before-midnight 0.5d0)
    (multigr8::ledger-add ledger before-midnight 0.25d0)
    (multigr8::ledger-add ledger after-midnight 1d0)
    (is (= 0.75d0 (gethash "2026-12-01" ledger)))
    (is (= 1d0 (gethash "2026-12-02" ledger)))
    (is (equal '("2026-11-30" "2026-12-01" "2026-12-02")
               (mapcar (lambda (d) (multigr8::jget d "day"))
                       (coerce (multigr8::ledger-days ledger after-midnight 3) 'list))))
    (is (= 0 (multigr8::jget (aref (multigr8::ledger-days ledger after-midnight 3) 0) "usd")))))

(test refusals-explained-in-the-terminal
  ;; A refused host, explained where the agent's user looks (multigr8-1uy.11).
  (is (search "pypi.org" (multigr8::refusal-message "pypi.org" "PENDING")))
  (is (search "approve" (multigr8::refusal-message "pypi.org" "PENDING")))
  (is (search "refused" (multigr8::refusal-message "evil.example" "DROPPED")))
  (is (null (multigr8::refusal-message "pypi.org" "FORWARDED")))
  ;; A request the server answered with an error is no refusal; one gr8s stopped is,
  ;; in gr8s's words.
  (is (multigr8::explained-flow-p (multigr8::parse-json "{\"verdict\": \"DROPPED\", \"peerName\": \"pastebin.com\"}")))
  (is (not (multigr8::explained-flow-p
            (multigr8::parse-json "{\"verdict\": \"DROPPED\", \"l7\": {\"type\": \"http\", \"host\": \"api.anthropic.com\", \"code\": 429}}"))))
  (let ((stopped (multigr8::parse-json "{\"verdict\": \"DROPPED\", \"l7\": {\"type\": \"http\", \"host\": \"mcp-proxy.anthropic.com\", \"code\": 403, \"audit\": \"Authorization carries a gr8 stand-in credential\"}}")))
    (is (multigr8::explained-flow-p stopped))
    (is (search "stand-in" (multigr8::refusal-message "mcp-proxy.anthropic.com" "DROPPED" (multigr8::refused-request-reason stopped)))))
  (let ((explained '()) (now 10000))
    (is (multigr8::explain-due-p explained "pypi.org" now))
    (push (cons "pypi.org" now) explained)
    (is (not (multigr8::explain-due-p explained "pypi.org" (+ now 60))))
    (is (multigr8::explain-due-p explained "other.org" (+ now 60)))
    (is (multigr8::explain-due-p explained "pypi.org" (+ now 700)))))

(test templates
  ;; A session or mission kept as a template (multigr8-uuz.1).
  (let ((template (multigr8::session-template
                   (multigr8::obj "agent" "claude" "repo" "https://github.com/o/r" "base" "main" "branch" "multigr8/x"
                                  "title" "Fix flakes" "prompt" "Find the flake." "hosts" #("pypi.org") "size" "large"
                                  "startAt" "2026-12-01T00:00:00Z" "desired" "running" "mission" "m"))))
    (is (equal "Find the flake." (multigr8::jget template "prompt")))
    (is (equal "large" (multigr8::jget template "size")))
    (is (null (nth-value 1 (gethash "branch" template))))
    (is (null (nth-value 1 (gethash "startAt" template))))
    (is (null (nth-value 1 (gethash "desired" template))))
    (is (null (nth-value 1 (gethash "mission" template)))))
  (let ((template (multigr8::mission-template
                   (multigr8::obj "brief" "Fix them." "strategy" "backlog" "items" #("a" "b") "parallel" 3
                                  "agent" "claude" "usageCeiling" 50 "schedule" "0 2 * * *"))))
    (is (equal "backlog" (multigr8::jget template "strategy")))
    (is (= 3 (multigr8::jget template "parallel")))
    (is (= 50 (multigr8::jget template "usageCeiling"))))
  (is (equal "nightly-deps" (multigr8::template-key "Nightly deps!")))
  (signals multigr8::bad-request (multigr8::template-key "!!!"))
  (signals multigr8::bad-request (multigr8::validate-template (multigr8::obj "kind" "pizza" "spec" (multigr8::obj))))
  (signals multigr8::bad-request
    (multigr8::validate-template (multigr8::obj "kind" "mission" "spec" (multigr8::obj "strategy" "solo" "agent" "claude")))))

(test audit-events
  ;; Each action on a session, as a Kubernetes Event on its claim (multigr8-uuz.2).
  (let ((event (multigr8::audit-event "s-x" "agents" "stop" "stopped the session" "operator@10.0.0.5"
                                      (multigr8::parse-iso-time "2026-12-01T10:00:00Z"))))
    (is (equal "PersistentVolumeClaim" (multigr8::jget event "involvedObject" "kind")))
    (is (equal "s-x" (multigr8::jget event "involvedObject" "name")))
    (is (equal "agents" (multigr8::jget event "involvedObject" "namespace")))
    (is (equal "Stop" (multigr8::jget event "reason")))
    (is (equal "operator@10.0.0.5: stopped the session" (multigr8::jget event "message")))
    (is (equal "multigr8" (multigr8::jget event "source" "component")))
    (is (equal "2026-12-01T10:00:00Z" (multigr8::jget event "firstTimestamp")))
    (is (equal "s-x." (multigr8::jget event "metadata" "generateName"))))
  (is (equal "ApproveHost" (multigr8::jget (multigr8::audit-event "s-x" "a" "approve-host" "" "u" 0) "reason"))))

(test lessons
  ;; A project's lessons, told to every new session in it (multigr8-uuz.3).
  (let ((prompt (multigr8::prompt-with-lessons "Fix the flake." "https://github.com/o/r"
                                               (format nil "- Run make test-fast, not make test.~%"))))
    (is (search "Fix the flake." prompt))
    (is (search "Run make test-fast" prompt))
    (is (search ".multigr8/lessons.md" prompt)))
  (is (equal "" (multigr8::prompt-with-lessons "" "https://github.com/o/r" "- a lesson")))
  (is (equal "Just do it." (multigr8::prompt-with-lessons "Just do it." "" nil)))
  (is (search ".multigr8/lessons.md" (multigr8::prompt-with-lessons "Do it." "https://github.com/o/r" nil)))
  (is (equal "github-com-o-r" (multigr8::lessons-key "github.com/o/r")))
  (let ((text (multigr8::add-lesson "" "Use the staging DB" "2026-12-01")))
    (is (equal (format nil "- Use the staging DB (2026-12-01)~%") text))
    (is (search "Second" (multigr8::add-lesson text "Second" "2026-12-02"))))
  ;; Old lessons go first when there are too many.
  (let ((text (loop with text = "" for i below 500
                    do (setf text (multigr8::add-lesson text (format nil "lesson ~D ~A" i (make-string 40 :initial-element #\x)) "d"))
                    finally (return text))))
    (is (<= (length text) multigr8::+lessons-max+))
    (is (search "lesson 499" text))
    (is (not (search "lesson 0 " text))))
  (signals multigr8::bad-request (multigr8::add-lesson "" "   " "d")))

(test search-everywhere
  ;; One search over what each session said and did (multigr8-uuz.4).
  (let ((record (record :hook "finished")))
    (setf (multigr8::session-events record) (list (list 100 "state" "working → finished")
                                                  (list 90 "action" "operator: allowed pypi.org"))
          (multigr8::session-doing record) "Edit src/raft/election.go"
          (multigr8::session-screen record) (format nil "$ make test~%FAIL TestLeaderElection (3.2s)~%")
          (multigr8::session-hook-detail record) "The flaky election test is fixed."
          (multigr8::session-summary-cache record)
          (multigr8::obj "files" (vector (multigr8::obj "path" "src/raft/election.go"))))
    (flet ((where (query) (mapcar (lambda (m) (multigr8::jget m "where")) (multigr8::record-matches record (string-downcase query)))))
      (is (member "screen" (where "TestLeaderElection") :test #'equal))
      (is (member "timeline" (where "pypi.org") :test #'equal))
      (is (member "doing" (where "election.go") :test #'equal))
      (is (member "files" (where "election.go") :test #'equal))
      (is (member "message" (where "flaky election") :test #'equal))
      (is (null (where "kubernetes")))
      (let ((m (first (multigr8::record-matches record "testleaderelection"))))
        (is (search "TestLeaderElection" (multigr8::jget m "snippet")))
        (is (< (length (multigr8::jget m "snippet")) 200))))))

(test forks
  ;; A fork starts on a copy of its parent's claim (multigr8-uuz.5).
  (with-config ()
    (let* ((pod (multigr8::copier-pod "s-x-fork-ab12c" "s-x"))
           (spec (multigr8::jget pod "spec"))
           (volumes (coerce (multigr8::jget spec "volumes") 'list))
           (container (aref (multigr8::jget spec "containers") 0))
           (mounts (coerce (multigr8::jget container "volumeMounts") 'list)))
      (is (equal "s-x-fork-ab12c-copy" (multigr8::jget pod "metadata" "name")))
      (is (equal "Never" (multigr8::jget spec "restartPolicy")))
      (is (equal '("s-x" "s-x-fork-ab12c")
                 (mapcar (lambda (v) (multigr8::jget v "persistentVolumeClaim" "claimName")) volumes)))
      (is (eq t (multigr8::jget (first volumes) "persistentVolumeClaim" "readOnly")))
      (is (eq t (multigr8::jget (first mounts) "readOnly")))
      (is (search "tar" (format nil "~{~A ~}" (coerce (multigr8::jget container "command") 'list))))
      (is (equal '("ALL") (coerce (multigr8::jget container "securityContext" "capabilities" "drop") 'list)))
      (is (eq t (multigr8::jget spec "securityContext" "runAsNonRoot")))
      (is (eq nil (multigr8::jget spec "automountServiceAccountToken")))
      (is (null (multigr8::label pod multigr8::+label-session+)))))
  (let ((spec (multigr8::fork-spec (multigr8::obj "agent" "claude" "title" "Fix flakes" "prompt" "Go." "repo" "r"
                                                  "mission" "m" "startAt" "2026-12-01T00:00:00Z")
                                   "s-x")))
    (is (equal "Fix flakes (fork)" (multigr8::jget spec "title")))
    (is (equal "m" (multigr8::jget spec "mission")))
    (is (equal "" (multigr8::jget spec "startAt"))))
  (is (equal "s-x (fork)" (multigr8::jget (multigr8::fork-spec (multigr8::obj "agent" "bash" "title" "") "s-x") "title")))
  (is (equal "Go (as of 20261201-100000)"
             (multigr8::jget (multigr8::fork-spec (multigr8::obj "agent" "bash" "title" "Go") "s-x" :snapshot "20261201-100000") "title"))))

(test rewind
  ;; Snapshots at each finished turn, and a fork from one (multigr8-uuz.6).
  (is (equal '("20261201-100000" "20261201-110000")
             (multigr8::add-snapshot-stamp '("20261201-100000") "20261201-110000")))
  (is (= 20 (length (reduce #'multigr8::add-snapshot-stamp
                            (loop for i below 25 collect (format nil "20261201-~6,'0D" i))
                            :initial-value '()))))
  (is (equal "20261201-000024" (car (last (reduce #'multigr8::add-snapshot-stamp
                                                  (loop for i below 25 collect (format nil "20261201-~6,'0D" i))
                                                  :initial-value '())))))
  (is (multigr8::snapshot-stamp-p "20261201-100000"))
  (is (not (multigr8::snapshot-stamp-p "20261201-10000; rm -rf /")))
  (with-config ()
    (let* ((pod (multigr8::copier-pod "s-x-fork-ab12c" "s-x" :snapshot "20261201-100000"))
           (command (coerce (multigr8::jget (aref (multigr8::jget pod "spec" "containers") 0) "command") 'list)))
      (is (member "20261201-100000" command :test #'equal))
      (is (some (lambda (arg) (search "refs/multigr8/snapshots" arg)) command)))))

(test rewind-restores-each-agents-conversation
  ;; The snapshot and restore scripts, run in a scratch home: a rewound session's
  ;; conversation is as it was, Codex's as well as Claude's (multigr8-bnp).
  (let ((home (format nil "~Amultigr8-rewind-~D/" (uiop:native-namestring (uiop:temporary-directory))
                      (random 1000000000 (make-random-state t)))))
    (flet ((write-file (path text)
             (ensure-directories-exist (merge-pathnames path home))
             (with-open-file (out (merge-pathnames path home) :direction :output :if-exists :supersede)
               (write-string text out)))
           (read-file (path)
             (and (probe-file (merge-pathnames path home)) (uiop:read-file-string (merge-pathnames path home))))
           (sh (&rest args)
             (uiop:run-program (list* "env" (format nil "HOME=~A" home) "sh" "-c" args) :output :string)))
      (unwind-protect
           (progn
             (write-file ".claude/projects/-home-agent-work/a.jsonl" "claude turn 1")
             (write-file ".codex/sessions/2026/12/11/rollout-a.jsonl" "codex turn 1")
             (sh multigr8::+snapshot-script+ "snapshot" "20261211-100000")
             (write-file ".claude/projects/-home-agent-work/a.jsonl" "claude turn 2")
             (write-file ".codex/sessions/2026/12/11/rollout-a.jsonl" "codex turn 2")
             (write-file ".codex/sessions/2026/12/11/rollout-b.jsonl" "a later codex conversation")
             (sh multigr8::+restore-script+ "restore" "20261211-100000" home)
             (is (equal "claude turn 1" (read-file ".claude/projects/-home-agent-work/a.jsonl")))
             (is (equal "codex turn 1" (read-file ".codex/sessions/2026/12/11/rollout-a.jsonl")))
             (is (null (read-file ".codex/sessions/2026/12/11/rollout-b.jsonl"))))
        (uiop:delete-directory-tree (uiop:ensure-directory-pathname home) :validate t)))))

(test passkey-primitives
  ;; What a passkey login checks (multigr8-uss): ES256 over libcrypto, CBOR, the
  ;; authenticator's data, and the browser's client data.
  (flet ((hex (s) (multigr8::unhex s)))
    (let ((x (hex "12b0a8b8055e6db18f6c32f34c927086f55f662f7f358064c6b8cecae1279593")) (y (hex "5b9f18b1028ce281906ee96eebb24d699fd164de34320c67faa82251bec5531b"))
          (message (multigr8::octets "multigr8 passkey test message"))
          (sig (hex "30460221009c3ec1017a3626ad45cf0a5eee306af681541d067c0431151d077334b9717cd3022100fecf1ff98da6b9973a3195334f3c5b9a92f1b2ff221c05b5cd235e015fed23c6")))
      (is (multigr8::es256-verify x y message sig))
      (is (not (multigr8::es256-verify x y (multigr8::octets "another message") sig)))
      (is (not (multigr8::es256-verify x y message (hex "3006020101020101"))))
      (is (not (multigr8::es256-verify y x message sig))))
    (let ((map (multigr8::cbor-decode (hex "a201020326"))))
      (is (= 2 (gethash 1 map)))
      (is (= -7 (gethash 3 map))))
    (is (equal "fmt" (first (multigr8::cbor-decode (hex "8263666d74f5")))))
    ;; authenticator data: rpIdHash, flags (UP UV AT), counter 1, an attested credential.
    (let* ((rp (multigr8::sha256 "localhost"))
           (data (concatenate '(vector (unsigned-byte 8)) rp (hex "4500000001") (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0)
                              (hex "0004deadbeef") (hex "a501020326200121582012b0a8b8055e6db18f6c32f34c927086f55f662f7f358064c6b8cecae12795932258205b9f18b1028ce281906ee96eebb24d699fd164de34320c67faa82251bec5531b")))
           (parsed (multigr8::parse-auth-data data)))
      (is (equalp rp (multigr8::jget parsed "rpIdHash")))
      (is (multigr8::jget parsed "userPresent"))
      (is (= 1 (multigr8::jget parsed "signCount")))
      (is (equalp (hex "deadbeef") (multigr8::jget parsed "credentialId")))
      (is (equalp (hex "12b0a8b8055e6db18f6c32f34c927086f55f662f7f358064c6b8cecae1279593") (multigr8::jget parsed "x")))
      (is (equalp (hex "5b9f18b1028ce281906ee96eebb24d699fd164de34320c67faa82251bec5531b") (multigr8::jget parsed "y"))))
    (let ((client (multigr8::octets "{\"type\":\"webauthn.get\",\"challenge\":\"q83v\",\"origin\":\"http://localhost:8090\"}")))
      (is (multigr8::client-data-ok-p client "webauthn.get" (hex "abcdef") "http://localhost:8090"))
      (is (not (multigr8::client-data-ok-p client "webauthn.create" (hex "abcdef") "http://localhost:8090")))
      (is (not (multigr8::client-data-ok-p client "webauthn.get" (hex "abcdee") "http://localhost:8090")))
      (is (not (multigr8::client-data-ok-p client "webauthn.get" (hex "abcdef") "http://evil.example"))))))

(test passkey-challenges-work-once
  ;; A challenge is ours, and good once: a replayed answer finds it gone (multigr8-uss).
  (let* ((challenge (multigr8::issue-challenge))
         (client (multigr8::octets (format nil "{\"type\":\"webauthn.get\",\"challenge\":\"~A\"}"
                                           (multigr8::base64-encode challenge :url t)))))
    (is (equalp challenge (multigr8::take-challenge client)))
    (is (null (multigr8::take-challenge client))))
  (is (null (multigr8::take-challenge (multigr8::octets "{\"challenge\":\"AAAA\"}"))))
  (is (null (multigr8::take-challenge (multigr8::octets "not json")))))

(test web-push-crypto
  ;; What Web Push needs (multigr8-5r0): HKDF (RFC 5869, test case 1), AES-128-GCM
  ;; (the GCM spec's test cases 1 and 2), P-256 keys from a scalar, ECDH, ES256.
  (flet ((hex (s) (multigr8::unhex s)))
    (is (equalp (hex "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
                (multigr8::hkdf (hex "000102030405060708090a0b0c") (make-array 22 :element-type '(unsigned-byte 8) :initial-element #x0b)
                                (hex "f0f1f2f3f4f5f6f7f8f9") 42)))
    (let ((key (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0))
          (iv (make-array 12 :element-type '(unsigned-byte 8) :initial-element 0)))
      (is (equalp (hex "58e2fccefa7e3061367f1d57a4e7455a")
                  (multigr8::aes-128-gcm-encrypt key iv (make-array 0 :element-type '(unsigned-byte 8)))))
      (is (equalp (hex "0388dace60b6a392f328c2b971b2fe78ab6e47d42cec13bdf53a67b21257bddf")
                  (multigr8::aes-128-gcm-encrypt key iv (make-array 16 :element-type '(unsigned-byte 8) :initial-element 0)))))
    (let* ((a (multigr8::p256-scalar (multigr8::sha256 "alice")))
           (b (multigr8::p256-scalar (multigr8::sha256 "bob")))
           (a-point (multigr8::p256-public-point a))
           (b-point (multigr8::p256-public-point b)))
      (is (= 65 (length a-point)))
      (is (= 4 (aref a-point 0)))
      (is (equalp (multigr8::ecdh a b-point) (multigr8::ecdh b a-point)))
      (is (= 32 (length (multigr8::ecdh a b-point))))
      (let* ((message (multigr8::octets "a JWT's signing input"))
             (raw (multigr8::es256-sign a message)))
        (is (= 64 (length raw)))
        (is (multigr8::es256-verify (subseq a-point 1 33) (subseq a-point 33) message (multigr8::raw-signature-der raw)))
        (is (not (multigr8::es256-verify (subseq b-point 1 33) (subseq b-point 33) message (multigr8::raw-signature-der raw))))))))

(test prompt-briefs
  ;; A title for a session that has none: its prompt's first line (multigr8-a6s).
  (is (string= "Fix the flaky raft test" (multigr8::prompt-brief (format nil "~%  Fix the flaky raft test  ~%and more"))))
  (is (null (multigr8::prompt-brief "")))
  (is (null (multigr8::prompt-brief nil)))
  (is (= 10 (length (multigr8::prompt-brief "abcdefghijklmnop" 10))))
  (is (string= "abcdefghi…" (multigr8::prompt-brief "abcdefghijklmnop" 10))))

(test session-states
  (is (string= "starting" (multigr8::session-state (record :phase nil))))
  (is (string= "stopped" (multigr8::session-state (record :phase nil :desired "stopped"))))
  (is (string= "starting" (multigr8::session-state (record :phase "Pending"))))
  (is (string= "failed" (multigr8::session-state (record :phase "Failed"))))
  (is (string= "working" (multigr8::session-state (record))))
  (is (string= "needs-you" (multigr8::session-state (record :hook "needs-input"))))
  (is (string= "finished" (multigr8::session-state (record :hook "finished"))))
  (is (string= "needs-you" (multigr8::session-state (record :hook "working" :approvals '(("x.org" . 0))))))
  (is (string= "working" (multigr8::session-state (record :agent "bash" :activity (get-universal-time)))))
  ;; A quiet shell is idle, not waiting on a decision (multigr8-6h3).
  (is (string= "idle" (multigr8::session-state (record :agent "bash" :activity (- (get-universal-time) 600))))))

(test a-reported-turn-outlasts-a-looping-screen
  ;; A turn the agent reported finished, or a question it asked, stays so while its
  ;; screen alternates, a cursor or a clock; only a working agent's loop is stuck
  ;; (multigr8-5p7).
  (flet ((looping (record)
           (setf (multigr8::session-screen-history record)
                 (loop for i below 8 collect (cons (if (evenp i) "a" "b") (get-universal-time))))
           record))
    (is (string= "finished" (multigr8::session-state (looping (record :hook "finished")))))
    (is (string= "needs-you" (multigr8::session-state (looping (record :hook "needs-input")))))
    (is (string= "stuck" (multigr8::session-state (looping (record :hook "working")))))))

(test silence-is-published
  ;; A state the clock changes, not an event, still reaches browsers, once
  ;; (multigr8-20k.7).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (subscriber (multigr8::subscribe)))
      (unwind-protect
           (let ((record (record :agent "bash" :activity (get-universal-time))))
             (setf (gethash "s-x" multigr8::*sessions*) record)
             (multigr8::changed record)
             (multigr8::next-message subscriber 0)
             (setf (multigr8::session-activity record) (- (get-universal-time) 600))
             (multigr8::publish-clock-changes)
             (let ((messages (loop for m = (multigr8::next-message subscriber 0) while m collect m)))
               (is (some (lambda (m) (and (search "event: session" m) (search "\"idle\"" m))) messages))
               (is (some (lambda (m) (search "event: notify" m)) messages)))
             (multigr8::publish-clock-changes)
             (is (null (multigr8::next-message subscriber 0))))
        (multigr8::unsubscribe subscriber)))))

(test a-quiet-agent-is-published
  ;; The agent's state changes with the clock too: a shell's output 20 s old is no
  ;; longer work, though its session's state hasn't moved; browsers hear of it, once
  ;; (multigr8-dmy.16).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (subscriber (multigr8::subscribe)))
      (unwind-protect
           (let ((record (record :agent "bash" :activity (get-universal-time))))
             (setf (gethash "s-x" multigr8::*sessions*) record)
             (multigr8::changed record)
             (is (equal "working" (multigr8::agent-state record)))
             (loop while (multigr8::next-message subscriber 0))
             (setf (multigr8::session-activity record) (- (get-universal-time) 60))
             (is (equal "idle" (multigr8::agent-state record)))
             (multigr8::publish-clock-changes)
             (let ((messages (loop for m = (multigr8::next-message subscriber 0) while m collect m)))
               (is (some (lambda (m) (and (search "event: session" m) (search "\"agentState\":\"idle\"" m))) messages)))
             (multigr8::publish-clock-changes)
             (is (null (multigr8::next-message subscriber 0))))
        (multigr8::unsubscribe subscriber)))))

(test agent-exit
  ;; An agent that has exited is finished or failed, never working (multigr8-3b5).
  (is (string= "failed" (multigr8::session-state (record :hook "failed"))))
  (is (string= "finished" (multigr8::session-state (record :hook "finished"))))
  (is (string= "failed" (multigr8::session-state (record :agent "bash" :hook "failed"
                                                         :activity (get-universal-time)))))
  (is (string= "finished" (multigr8::session-state (record :agent "bash" :hook "finished"
                                                           :activity (get-universal-time)))))
  ;; Still a running Pod: it holds a slot in the queue.
  (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
    (setf (gethash "s-x" multigr8::*sessions*) (record :hook "failed"))
    (is (= 1 (multigr8::running-count))))
  ;; What the exit says, and out of memory only on the cgroup's evidence (multigr8-jlb).
  (is (string= "Agent exited · 137" (multigr8::exit-detail 137 nil)))
  (is (search "out of memory" (multigr8::exit-detail 137 t)))
  (is (string= "Agent exited · 137" (multigr8::hook-detail "failed" "{\"exit\":137,\"oomKill\":false}")))
  (is (search "out of memory" (multigr8::hook-detail "failed" "{\"exit\":137,\"oomKill\":true}")))
  (is (string= "finished its turn" (multigr8::hook-detail "finished" ""))))

(test hook-event-lines
  ;; A line of a session's event file (multigr8-ten): its id, state and body, and
  ;; nothing from a line that isn't exactly one.
  (multiple-value-bind (id state body)
      (multigr8::parse-hook-line (format nil "1764550000123456789 finished ~A"
                                         (multigr8::base64-encode (multigr8::utf8 "{\"exit\":0}"))))
    (is (= 1764550000123456789 id))
    (is (string= "finished" state))
    (is (string= "{\"exit\":0}" body)))
  (is (string= "" (nth-value 2 (multigr8::parse-hook-line "12 working "))))
  (dolist (bad '("" "12" "12 working" "x12 working " "12 rm-rf " "12 working !!!!"
                 "12 working abc" "12  working " "123456789012345678901 working "))
    (is (null (multigr8::parse-hook-line bad)) "~S" bad))
  ;; Lines are cut at newlines across reads; one too long is dropped, and the next
  ;; line still read.
  (let ((lines '())
        (multigr8::*hook-lines-dropped* 0))
    (let ((reader (multigr8::hook-line-reader (lambda (line) (push line lines)))))
      (funcall reader (multigr8::utf8 (format nil "1 activity ~%2 act")))
      (funcall reader (multigr8::utf8 (format nil "ivity ~%")))
      (funcall reader (make-array (+ multigr8::+hook-line-max+ 10) :element-type '(unsigned-byte 8)
                                                                    :initial-element 65))
      (funcall reader (multigr8::utf8 (format nil "~%3 doing ~%"))))
    (is (equal '("1 activity " "2 activity " "3 doing ") (reverse lines)))
    (is (= 1 multigr8::*hook-lines-dropped*))))

(test activity-reports
  ;; A session's own report of output, for agents without hooks (multigr8-20k.3):
  ;; the GUI keeps the time it heard it, and writes nothing to the cluster.
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
      (setf (gethash "s-x" multigr8::*sessions*)
            (record :agent "bash" :activity (- (get-universal-time) 600)))
      (is (string= "idle" (multigr8::session-state (gethash "s-x" multigr8::*sessions*))))
      (multigr8::record-activity "s-x")
      (let ((record (gethash "s-x" multigr8::*sessions*)))
        (is (<= (- (get-universal-time) (multigr8::session-activity record)) 1))
        (is (string= "working" (multigr8::session-state record))))
      ;; Not a state: it leaves an agent's hook state alone.
      (setf (gethash "s-y" multigr8::*sessions*) (record :hook "needs-input"))
      (setf (multigr8::session-name (gethash "s-y" multigr8::*sessions*)) "s-y")
      (multigr8::record-activity "s-y")
      (is (string= "needs-you" (multigr8::session-state (gethash "s-y" multigr8::*sessions*)))))))

(test notification-text
  (multiple-value-bind (title body)
      (multigr8::notification-text (multigr8::obj "name" "s-x" "title" "Fix" "state" "needs-you"
                                                   "approvals" (vector (multigr8::obj "host" "pypi.org"))))
    (is (string= "Fix needs you" title))
    (is (search "pypi.org" body)))
  (is (string= "s-x finished"
               (multigr8::notification-text (multigr8::obj "name" "s-x" "title" "" "state" "finished")))))

(test hook-detail
  (is (string= "Claude needs your permission to use Bash"
               (multigr8::hook-detail "needs-input" "{\"message\":\"Claude needs your permission to use Bash\"}")))
  (is (string= "finished its turn" (multigr8::hook-detail "finished" ""))))

;;; Review

(test review-sections
  (let ((sections (multigr8::split-sections
                   (format nil "@@branch b~%@@base origin/main abc~%@@status~%## b~% M x~%@@patch~%+a~%-b"))))
    (is (string= "b" (gethash "branch" sections)))
    (is (string= "origin/main abc" (gethash "base" sections)))
    (is (string= (format nil "## b~% M x") (gethash "status" sections)))
    (is (string= (format nil "+a~%-b") (gethash "patch" sections)))))

;;; Login

(test passwords
  (let ((hash (multigr8::hash-password "correct horse" :iterations 1000)))
    (is (multigr8::check-password "correct horse" hash))
    (is (not (multigr8::check-password "wrong" hash)))
    (is (not (multigr8::check-password "correct horse" "plain")))))

(test cookies
  (with-config ()
    (let ((cookie (multigr8::make-login-cookie)))
      (is (multigr8::valid-login-cookie-p cookie))
      (is (not (multigr8::valid-login-cookie-p (concatenate 'string cookie "x"))))
      (is (not (multigr8::valid-login-cookie-p "user.99999999999.forged")))
      (let ((multigr8::*config* (multigr8::make-config :secret (multigr8::utf8 "other"))))
        (is (not (multigr8::valid-login-cookie-p cookie)))))))

;;; Later: sizes, queue, schedule, AgentSession

(test sizes
  (let ((sizes (multigr8::parse-sizes
                "{\"large\": {\"cpu\": \"8\", \"memory\": \"16Gi\", \"cpuRequest\": \"2\",
                  \"nodeSelector\": {\"kubernetes.io/hostname\": \"big\"}}}")))
    (with-config (:sizes sizes)
      (let* ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash" "size" "large")))
             (resources (multigr8::jget pod "spec" "containers" 0 "resources")))
        (is (equal "big" (multigr8::jget pod "spec" "nodeSelector" "kubernetes.io/hostname")))
        (is (equal "8" (multigr8::jget resources "limits" "cpu")))
        (is (equal "2" (multigr8::jget resources "requests" "cpu")))
        (is (equal "16Gi" (multigr8::jget resources "requests" "memory"))))
      (let ((pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "bash"))))
        (is (null (multigr8::jget pod "spec" "nodeSelector")))
        (is (equal "2" (multigr8::jget pod "spec" "containers" 0 "resources" "limits" "cpu"))))
      (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "bash" "size" "huge")))
      (is (multigr8::validate-spec (multigr8::obj "agent" "bash" "size" "large"))))))

(test schedule
  (is (multigr8::start-due-p (multigr8::obj)))
  (is (multigr8::start-due-p (multigr8::obj "startAt" "")))
  (is (multigr8::start-due-p (multigr8::obj "startAt" "2020-01-01T00:00:00Z")))
  (is (not (multigr8::start-due-p (multigr8::obj "startAt" "2999-01-01T00:00:00Z"))))
  (signals multigr8::bad-request (multigr8::validate-spec (multigr8::obj "agent" "bash" "startAt" "tomorrow")))
  (is (= (encode-universal-time 0 30 9 1 12 2026 0) (multigr8::parse-iso-time "2026-12-01T09:30:00Z"))))

(test queued-state
  (is (string= "queued" (multigr8::session-state (record :phase nil :desired "queued"))))
  (with-config ()
    (let ((claim (multigr8::build-claim "s-x" (multigr8::obj "agent" "bash" "startAt" "2999-01-01T00:00:00Z"
                                                             "desired" "queued"))))
      (is (equal "queued" (multigr8::annotation claim "multigr8.gr8s.io/desired")))
      (is (search "2999" (multigr8::queue-detail claim))))))

(test agent-sessions
  (let ((object (multigr8::parse-json
                 "{\"apiVersion\": \"multigr8.gr8s.io/v1alpha1\", \"kind\": \"AgentSession\",
                   \"metadata\": {\"name\": \"Fix Flaky\", \"uid\": \"u1\"},
                   \"spec\": {\"agent\": \"codex\", \"repo\": \"https://github.com/a/b\", \"running\": false}}")))
    (is (string= "s-fix-flaky" (multigr8::agent-session-session-name object)))
    (is (not (multigr8::agent-session-wants-running-p object)))
    (let ((spec (multigr8::agent-session-spec object)))
      (is (string= "codex" (multigr8::jget spec "agent")))
      (is (string= "Fix Flaky" (multigr8::jget spec "agentSession")))
      (is (multigr8::validate-spec spec)))
    (with-config ()
      (let ((claim (multigr8::build-claim "s-fix-flaky" (multigr8::agent-session-spec object) :owner object)))
        (is (equal "AgentSession" (multigr8::jget claim "metadata" "ownerReferences" 0 "kind")))
        (is (equal "u1" (multigr8::jget claim "metadata" "ownerReferences" 0 "uid"))))))
  (is (multigr8::agent-session-wants-running-p (multigr8::parse-json "{\"spec\": {}}"))))

;;; Network history and approvals from flows

(test flow-history
  (let* ((dir (format nil "/tmp/multigr8-test-~A/" (multigr8::hex (multigr8::random-bytes 4))))
         (flow (multigr8::parse-json
                "{\"pod\": \"s-x\", \"verdict\": \"FORWARDED\", \"time\": \"2026-12-01T00:00:00Z\",
                  \"l7\": {\"host\": \"api.anthropic.com\", \"method\": \"POST\", \"path\": \"/v1/messages\", \"status\": 200},
                  \"program\": \"/usr/local/bin/claude\"}")))
    (with-config (:data-directory dir)
      (unwind-protect
           (progn
             (multigr8::record-flow "s-x" flow)
             (multigr8::record-flow "s-x" (multigr8::parse-json
                                           "{\"pod\": \"s-x\", \"verdict\": \"DROPPED\", \"peerName\": \"pastebin.com\"}"))
             (let ((history (multigr8::session-history "s-x")))
               (is (= 2 (length history)))
               (is (equal "pastebin.com" (multigr8::jget history 0 "host")) "newest first")
               (is (equal "POST" (multigr8::jget history 1 "method")))
               (is (equal "/usr/local/bin/claude" (multigr8::jget history 1 "program")))
               ;; gr8s names the status code "code".
               (is (= 401 (multigr8::jget (multigr8::summarize-flow
                                           (multigr8::parse-json "{\"verdict\": \"DROPPED\", \"l7\": {\"type\": \"http\", \"host\": \"mcp-proxy.anthropic.com\", \"code\": 401}}"))
                                          "status")))
               ;; A packet flow keeps its peer, protocol and direction (multigr8-dvt).
               (let ((packet (multigr8::summarize-flow
                              (multigr8::parse-json "{\"verdict\": \"FORWARDED\", \"direction\": \"egress\", \"protocol\": \"UDP\", \"peerAddress\": \"10.43.0.10\", \"peerPort\": 53}"))))
                 (is (equal "10.43.0.10" (multigr8::jget packet "address")))
                 (is (= 53 (multigr8::jget packet "port")))
                 (is (equal "UDP" (multigr8::jget packet "protocol")))
                 (is (equal "egress" (multigr8::jget packet "direction")))))
             ;; A restarted GUI reads it back from its data directory.
             (clrhash multigr8::*history*)
             (is (= 2 (length (multigr8::session-history "s-x"))))
             (multigr8::forget-session-history "s-x")
             (is (= 0 (length (multigr8::session-history "s-x")))))
        (uiop:delete-directory-tree (pathname dir) :validate t :if-does-not-exist :ignore)))))

(test pending-flows-become-approvals
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
      (setf (gethash "s-x" multigr8::*sessions*) (record :hook "working"))
      (multigr8::flow-event (multigr8::parse-json
                             "{\"pod\": \"s-x\", \"verdict\": \"PENDING\", \"l7\": {\"host\": \"PyPI.org\"}}"))
      (multigr8::flow-event (multigr8::parse-json
                             "{\"pod\": \"s-x\", \"verdict\": \"PENDING\", \"l7\": {\"host\": \"pypi.org\"}}"))
      (multigr8::flow-event (multigr8::parse-json
                             "{\"pod\": \"other\", \"verdict\": \"PENDING\", \"l7\": {\"host\": \"evil.example\"}}"))
      (let ((record (gethash "s-x" multigr8::*sessions*)))
        (is (equal '("pypi.org") (mapcar #'car (multigr8::session-approvals record))))
        (is (string= "needs-you" (multigr8::session-state record))))
      (is (null (gethash "other" multigr8::*sessions*))))))

(test answered-and-replayed-requests-are-no-question
  ;; A restarted GUI's flow watch replays hours of flows: a request the node let go
  ;; long ago, or a host already allowed, refused or allowed for every session, asks
  ;; nothing (multigr8-1aj).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (multigr8::*global-hosts-cache* (cons '("proxy.golang.org") (get-universal-time)))
          (record (record :hook "working")))
      (setf (gethash "multigr8.gr8s.io/approved" (multigr8::jget (multigr8::session-claim record) "metadata" "annotations"))
            "[\"pypi.org\"]"
            (gethash "multigr8.gr8s.io/refused" (multigr8::jget (multigr8::session-claim record) "metadata" "annotations"))
            "[\"evil.example\"]")
      (setf (gethash "s-x" multigr8::*sessions*) record)
      (flet ((pending (host &optional (age 0))
               (multigr8::flow-event
                (multigr8::obj "pod" "s-x" "verdict" "PENDING" "l7" (multigr8::obj "host" host)
                               "time" (multigr8::iso-time (- (get-universal-time) age))))))
        (pending "old.example" 3600)
        (pending "pypi.org")
        (pending "evil.example")
        (pending "proxy.golang.org")
        (is (null (multigr8::session-approvals record)))
        (pending "new.example" 30)
        (is (equal '("new.example") (mapcar #'car (multigr8::session-approvals record))))))))

(test wildcards-answer-what-they-cover
  ;; *.blob.core.windows.net, as gr8s reads it: any name under it, not itself
  ;; (multigr8-1aj.1).
  (is (multigr8::host-matches-p "*.blob.core.windows.net" "productionresultssa9.blob.core.windows.net"))
  (is (multigr8::host-matches-p "*.github.com" "a.b.GitHub.com"))
  (is (not (multigr8::host-matches-p "*.github.com" "github.com")))
  (is (not (multigr8::host-matches-p "*.github.com" "evilgithub.com")))
  (is (multigr8::host-matches-p "pypi.org" "PyPI.org."))
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (multigr8::*global-hosts-cache* (cons '("*.blob.core.windows.net") (get-universal-time)))
          (record (record :hook "working")))
      (setf (gethash "s-x" multigr8::*sessions*) record)
      (multigr8::flow-event (multigr8::obj "pod" "s-x" "verdict" "PENDING" "time" (multigr8::iso-time)
                                           "l7" (multigr8::obj "host" "productionresultssa30.blob.core.windows.net")))
      (multigr8::flow-event (multigr8::obj "pod" "s-x" "verdict" "PENDING" "time" (multigr8::iso-time)
                                           "l7" (multigr8::obj "host" "blob.core.windows.net")))
      (is (equal '("blob.core.windows.net") (mapcar #'car (multigr8::session-approvals record)))))))

(test s3-requests-are-signed-as-aws-signs-them
  ;; Signature V4, as a separate implementation from AWS's description computes it;
  ;; RustFS took the same signing for a bucket and an STS key (multigr8-kdw.12).
  (let ((empty (multigr8::hex (multigr8::sha256 ""))))
    (is (string= (format nil "AWS4-HMAC-SHA256 Credential=ACCESS/20261204/us-east-1/s3/aws4_request, ~
SignedHeaders=host;x-amz-content-sha256;x-amz-date, ~
Signature=bfd37654cf73a9b2ed5000301a30acd8c0d4a7e51db34e76a38b6b4169ff5824")
                 (multigr8::sigv4-authorization "PUT" "http://s3.example:9000/mg8-x" empty "20261204T120000Z"
                                                '("ACCESS" . "SECRET") "s3"))))
  (is (string= "20261204T120000Z" (multigr8::amz-date (encode-universal-time 0 0 12 4 12 2026 0))))
  ;; A session's key reaches its project's bucket alone.
  (let ((policy (multigr8::parse-json (multigr8::bucket-policy "mg8-atgreen-x"))))
    (is (equalp #("arn:aws:s3:::mg8-atgreen-x" "arn:aws:s3:::mg8-atgreen-x/*")
                (multigr8::jget policy "Statement" 0 "Resource"))))
  (is (string= "AKID" (multigr8::xml-text "<R><AccessKeyId>AKID</AccessKeyId></R>" "AccessKeyId")))
  (is (null (multigr8::xml-text "<R/>" "AccessKeyId"))))

(test sessions-in-a-project-get-its-bucket
  (with-config (:egress :gr8s :s3-endpoint "http://rustfs:9000")
    (let* ((spec (multigr8::obj "agent" "claude" "project" "atgreen-x"))
           (env (multigr8::jget (multigr8::build-pod "s-x" spec) "spec" "containers" 0 "env")))
      (is (equal "mg8-atgreen-x" (multigr8::jget (find-named "MULTIGR8_BUCKET" env) "value")))
      (is (equal "http://s3.gr8s.internal:9000" (multigr8::jget (find-named "AWS_ENDPOINT_URL" env) "value")))
      (is (equal "/home/agent/.multigr8/aws-config" (multigr8::jget (find-named "AWS_CONFIG_FILE" env) "value")))
      (is (null (find-named "AWS_SECRET_ACCESS_KEY" env)) "no key in the Pod spec: the GUI writes one in")
      (is (member "s3.gr8s.internal" (multigr8::session-hosts spec) :test #'string=)))
    ;; Without a project there is no bucket, and no host for it.
    (let ((spec (multigr8::obj "agent" "claude")))
      (is (null (find-named "MULTIGR8_BUCKET" (multigr8::jget (multigr8::build-pod "s-x" spec) "spec" "containers" 0 "env"))))
      (is (not (member "s3.gr8s.internal" (multigr8::session-hosts spec) :test #'string=))))))

(defmacro with-functions ((&rest bindings) &body body)
  "BODY with each (NAME FUNCTION) of BINDINGS standing in for the global function NAME."
  (let ((saved (loop repeat (length bindings) collect (gensym))))
    `(let ,(loop for (name) in bindings for g in saved collect `(,g (fdefinition ',name)))
       (unwind-protect
            (progn ,@(loop for (name function) in bindings collect `(setf (fdefinition ',name) ,function))
                   ,@body)
         ,@(loop for (name) in bindings for g in saved collect `(setf (fdefinition ',name) ,g))))))

(test s3-keys-are-written-into-sessions
  ;; The GUI writes each session's key into its Pod through the API, and again only
  ;; for a new Pod or before the key ends; a session that can't be written is tried
  ;; again within a minute (multigr8-7p3).
  (let ((multigr8::*sessions* (make-hash-table :test 'equal))
        (multigr8::*s3-delivered* (make-hash-table :test 'equal))
        (writes '())
        (fail nil)
        (expiration (multigr8::iso-time (+ (get-universal-time) 43200))))
    (flet ((session (name uid &optional (bucket "mg8-p"))
             (setf (gethash name multigr8::*sessions*)
                   (multigr8::make-session
                    :name name :claim (multigr8::obj "metadata" (multigr8::obj "name" name))
                    :pod (multigr8::obj "metadata" (multigr8::obj "uid" uid)
                                        "status" (multigr8::obj "phase" "Running")
                                        "spec" (multigr8::obj "containers"
                                                              (vector (multigr8::obj "name" "agent" "env"
                                                                                     (if bucket
                                                                                         (vector (multigr8::obj "name" "MULTIGR8_BUCKET" "value" bucket))
                                                                                         #())))))))))
      (with-functions ((multigr8::session-s3-key
                        (lambda (name) (multigr8::obj "AccessKeyId" (format nil "K-~A" name) "Expiration" expiration)))
                       (multigr8::exec-run
                        (lambda (namespace pod container command &key input max)
                          (declare (ignore namespace container max))
                          (push (list pod (multigr8::from-utf8 input) command) writes)
                          (if fail (values "denied" "Failure") (values "" nil)))))
        (session "s-a" "u1")
        (session "s-b" "u2" nil)
        (multigr8::deliver-s3-keys)
        (is (equal '("s-a") (mapcar #'first writes)) "only a session with a bucket")
        (is (search "K-s-a" (second (first writes))) "its own key")
        (is (search "/tmp/multigr8-s3-key.json" (format nil "~{~A ~}" (third (first writes)))) "outside its home")
        (multigr8::deliver-s3-keys)
        (is (= 1 (length writes)) "not again while it lasts")
        (session "s-a" "u3")
        (multigr8::deliver-s3-keys)
        (is (= 2 (length writes)) "again for a new Pod")
        (setf (cdr (gethash "s-a" multigr8::*s3-delivered*)) (get-universal-time))
        (multigr8::deliver-s3-keys)
        (is (= 3 (length writes)) "again before it ends")
        (setf fail t)
        (session "s-c" "u4")
        (multigr8::deliver-s3-keys)
        (is (<= (- (cdr (gethash "s-c" multigr8::*s3-delivered*)) (get-universal-time)) 60)
            "a failed write is tried again within a minute")
        (remhash "s-a" multigr8::*sessions*)
        (multigr8::deliver-s3-keys)
        (is (null (gethash "s-a" multigr8::*s3-delivered*)) "a session gone is forgotten")))))

(test hosts-for-every-session
  (is (equal '("pypi.org" "proxy.golang.org")
             (multigr8::parse-host-lines (format nil "PyPI.org~%  # a comment~%~%proxy.golang.org  # Go~%"))))
  (let ((multigr8::*global-hosts-cache* (cons '("proxy.golang.org") (get-universal-time))))
    (is (member "proxy.golang.org" (multigr8::session-hosts (multigr8::obj "agent" "claude")) :test #'string=))))

(test a-name-that-can-never-be-allowed-is-no-question
  ;; A name without a dot, which gr8s answers in ask mode like any other, can't go on
  ;; a session's hosts: it is refused at once, not offered to the user (2026-12-03).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
      (setf (gethash "s-x" multigr8::*sessions*) (record :hook "working"))
      (multigr8::flow-event (multigr8::parse-json
                             "{\"pod\": \"s-x\", \"verdict\": \"PENDING\", \"l7\": {\"host\": \"multigr8-build\"}}"))
      (let ((record (gethash "s-x" multigr8::*sessions*)))
        (is (null (multigr8::session-approvals record)))
        (is (find-if (lambda (event) (search "multigr8-build" (third event)))
                     (multigr8::session-events record)))))))

;; Claude Code runs with what it needs, its telemetry too (operator 2026-12-01).
(test claude-reaches-what-it-needs
  (let ((hosts (multigr8::agent-hosts (multigr8::find-agent "claude"))))
    (dolist (host '("api.anthropic.com" "claude.ai" "claude.com" "platform.claude.com"
                    "downloads.claude.ai" "mcp-proxy.anthropic.com"
                    "http-intake.logs.us5.datadoghq.com" "browser-intake-us5-datadoghq.com"))
      (is (member host hosts :test #'string=) "claude needs ~A" host))
    (is (every #'multigr8::valid-hostname-p hosts))))

;; A reopened flow watch replays recent flows, in no time order; each is handled once.
(test reopened-flow-watch-skips-what-it-handled
  (let ((multigr8::*seen-flows* (make-hash-table :test 'equal))
        (multigr8::*seen-flow-order* (make-array 0 :adjustable t :fill-pointer t))
        (multigr8::*flows-remembered* 3))
    (is (multigr8::new-flow-line-p "{\"time\":\"21:01\",\"node\":\"gr8s2\"}"))
    (is (multigr8::new-flow-line-p "{\"time\":\"20:46\",\"node\":\"gvision\"}") "older, from another node")
    (is (not (multigr8::new-flow-line-p "{\"time\":\"21:01\",\"node\":\"gr8s2\"}")) "replayed")
    (dotimes (i 10) (multigr8::new-flow-line-p (format nil "line ~D" i)))
    (is (<= (hash-table-count multigr8::*seen-flows*) 6) "remembers a bounded number")
    (is (not (multigr8::new-flow-line-p "line 9")) "the newest are remembered")))

;; A session goes in the project it names, which must be there and open, else its
;; repository's (multigr8-kdw.1).
(test sessions-go-in-the-project-they-name
  (let ((multigr8::*projects* (make-hash-table :test 'equal))
        (multigr8::*projects-off* nil))
    (setf (gethash "libffi" multigr8::*projects*) (multigr8::parse-json "{\"metadata\": {\"name\": \"libffi\"}, \"spec\": {}}")
          (gethash "old" multigr8::*projects*) (multigr8::parse-json "{\"metadata\": {\"name\": \"old\"}, \"spec\": {\"archived\": true}}")
          (gethash "going" multigr8::*projects*) (multigr8::parse-json "{\"metadata\": {\"name\": \"going\", \"deletionTimestamp\": \"2026-12-01T00:00:00Z\"}, \"spec\": {}}"))
    (flet ((project (json) (multigr8::spec-project (multigr8::parse-json json))))
      (is (equal "libffi" (project "{\"project\": \"libffi\", \"repo\": \"https://github.com/libffi/libffi\"}"))
          "the named project wins over the repository's")
      (signals multigr8::bad-request (project "{\"project\": \"nope\"}"))
      (signals multigr8::bad-request (project "{\"project\": \"old\"}"))
      (signals multigr8::bad-request (project "{\"project\": \"going\"}"))
      (is (null (project "{\"project\": \"\", \"repo\": \"\"}")) "no project, no repository: none"))))

;; The boot log: a starting session's steps from its Pod, as they happen.
(defparameter +booting-pod+
  "{\"metadata\": {\"creationTimestamp\": \"2026-12-01T22:47:05Z\"},
    \"spec\": {\"nodeName\": \"gr8s-local\",
               \"initContainers\": [{\"name\": \"clone\", \"image\": \"registry.example:5000/multigr8-agent:a6a84da\"},
                                    {\"name\": \"gr8\", \"image\": \"registry.example:5000/gr8:in-pod\"}],
               \"containers\": [{\"name\": \"agent\", \"image\": \"registry.example:5000/multigr8-agent:a6a84da\"}],
               \"readinessGates\": [{\"conditionType\": \"gr8s.io/NetworkReady\"}]},
    \"status\": {\"conditions\": [{\"type\": \"PodScheduled\", \"status\": \"True\", \"lastTransitionTime\": \"2026-12-01T22:47:06Z\"},
                                 {\"type\": \"gr8s.io/NetworkReady\", \"status\": \"True\", \"lastTransitionTime\": \"2026-12-01T22:47:07Z\"}],
               \"initContainerStatuses\": [~A],
               \"containerStatuses\": [~A]}}")

(defun booting-pod (inits containers)
  (multigr8::parse-json (format nil +booting-pod+ inits containers)))

(test boot-log-follows-the-pod
  (let ((claim (multigr8::parse-json "{\"metadata\": {\"annotations\": {\"multigr8.gr8s.io/repo\": \"https://github.com/libffi/libffi\", \"multigr8.gr8s.io/agent\": \"claude\"}}}")))
    (flet ((steps (pod) (map 'list (lambda (s) (list (multigr8::jget s "label") (multigr8::jget s "state")))
                             (multigr8::boot-steps claim pod))))
      ;; Pulling: scheduled and fenced, the image not yet on the node.
      (is (equal '(("scheduled on gr8s-local" "done") ("fencing the network (gr8s)" "done")
                   ("pulling multigr8-agent:a6a84da" "todo") ("cloning libffi/libffi" "todo")
                   ("copying gr8 in" "todo") ("starting claude" "todo"))
                 (steps (booting-pod "{\"name\": \"clone\", \"state\": {\"waiting\": {\"reason\": \"PodInitializing\"}}}"
                                     "{\"name\": \"agent\", \"state\": {\"waiting\": {\"reason\": \"PodInitializing\"}}}"))))
      ;; A pull that fails says so, on the pull.
      (let ((failed (multigr8::boot-steps claim (booting-pod "{\"name\": \"clone\", \"state\": {\"waiting\": {\"reason\": \"ImagePullBackOff\", \"message\": \"Back-off pulling image\"}}}" ""))))
        (is (equal "failed" (multigr8::jget (elt failed 2) "state")))
        (is (search "ImagePullBackOff" (multigr8::jget (elt failed 2) "note")))
        (is (equal "todo" (multigr8::jget (elt failed 3) "state")) "said once, on the pull, not the clone too"))
      ;; Cloning: the image is there, since the clone started.
      (is (equal '("cloning libffi/libffi" "todo")
                 (fourth (steps (booting-pod "{\"name\": \"clone\", \"state\": {\"running\": {\"startedAt\": \"2026-12-01T22:51:00Z\"}}}" "")))))
      (is (equal '("pulling multigr8-agent:a6a84da" "done")
                 (third (steps (booting-pod "{\"name\": \"clone\", \"state\": {\"running\": {\"startedAt\": \"2026-12-01T22:51:00Z\"}}}" "")))))
      ;; All done once the agent runs.
      (is (every (lambda (s) (equal "done" (second s)))
                 (steps (booting-pod "{\"name\": \"clone\", \"state\": {\"terminated\": {\"exitCode\": 0, \"startedAt\": \"2026-12-01T22:51:00Z\", \"finishedAt\": \"2026-12-01T22:51:32Z\"}}},
                                      {\"name\": \"gr8\", \"state\": {\"terminated\": {\"exitCode\": 0, \"startedAt\": \"2026-12-01T22:51:33Z\", \"finishedAt\": \"2026-12-01T22:51:37Z\"}}}"
                                     "{\"name\": \"agent\", \"state\": {\"running\": {\"startedAt\": \"2026-12-01T22:51:38Z\"}}}"))))
      ;; Before the Pod: one step.
      (is (equal '(("making the Pod" "todo")) (steps nil))))))

(test a-mission-has-a-phase
  ;; docs/prd.md, Phase 12 (multigr8-lck.1).
  (flet ((phase-of (spec status counts)
           (multigr8::mission-phase (multigr8::parse-json (format nil "{\"metadata\": {\"name\": \"m\"}, \"spec\": ~A, \"status\": ~A}" spec status))
                                    counts)))
    (let ((solo "{\"brief\": \"b\"}") (made "{\"made\": [\"s-m\"]}"))
      (is (equal "Running" (phase-of solo made '(("working" . 1)))))
      (is (equal "Running" (phase-of solo "{}" '())))
      (is (equal "Finished" (phase-of solo made '(("finished" . 1)))))
      (is (equal "Running" (phase-of solo made '(("finished" . 1) ("needs-you" . 1)))))
      (multiple-value-bind (phase reason) (phase-of solo made '())
        (is (equal "Blocked" phase))
        (is (search "gone" reason)))
      (is (equal "Paused" (phase-of "{\"brief\": \"b\", \"hold\": \"pause\"}" made '(("working" . 1)))))
      (is (search "stopped" (nth-value 1 (phase-of "{\"brief\": \"b\", \"hold\": \"stop\"}" made '(("stopped" . 1))))))
      (is (equal "Archived" (phase-of "{\"brief\": \"b\", \"archived\": true, \"hold\": \"pause\"}" made '())))
      ;; A pipeline plans until its plan is read; a plan with no items blocks it.
      (is (equal "Planning" (phase-of "{\"brief\": \"b\", \"strategy\": \"pipeline\"}" "{\"made\": [\"s-m-plan\"]}" '(("working" . 1)))))
      (is (equal "Blocked" (phase-of "{\"brief\": \"b\", \"strategy\": \"pipeline\"}" "{\"made\": [\"s-m-plan\"], \"refused\": \"no plan\"}"
                                  '(("finished" . 1)))))
      ;; Not finished while items are still to be made.
      (is (equal "Running" (phase-of "{\"brief\": \"b\", \"strategy\": \"parallel\", \"items\": [\"a\", \"b\"]}"
                                  "{\"made\": [\"s-m-1\"]}" '(("finished" . 1))))))))

(test a-held-or-archived-mission-takes-no-scheduled-runs
  ;; Runs recorded while archived would all start on Unarchive (multigr8-lck.6).
  (flet ((on (spec) (multigr8::mission-on-schedule-p
                     (multigr8::parse-json (format nil "{\"metadata\": {\"name\": \"m\"}, \"spec\": ~A}" spec)))))
    (is-true (on "{\"brief\": \"b\", \"schedule\": \"0 2 * * *\"}"))
    (is-false (on "{\"brief\": \"b\"}"))
    (is-false (on "{\"brief\": \"b\", \"schedule\": \"0 2 * * *\", \"archived\": true}"))
    (is-false (on "{\"brief\": \"b\", \"schedule\": \"0 2 * * *\", \"hold\": \"pause\"}"))
    (is-false (on "{\"brief\": \"b\", \"schedule\": \"0 2 * * *\", \"hold\": \"stop\"}"))))

(test workspace-and-agent-state-are-told-apart
  ;; multigr8-dmy.1: a workspace can be online while its agent idles, works, waits on
  ;; you or is blocked; with no signal, the agent's state is unknown, not working.
  (let ((now (get-universal-time)))
    (flet ((ws (&rest keys) (multigr8::workspace-state (apply #'record keys)))
           (ag (&rest keys) (multigr8::agent-state (apply #'record keys) :now now)))
      (is (equal "queued" (ws :phase nil :desired "queued")))
      (is (equal "starting" (ws :phase nil)))
      (is (equal "starting" (ws :phase "Pending")))
      (is (equal "stopped" (ws :phase nil :desired "stopped")))
      (is (equal "failed" (ws :phase "Failed")))
      (is (equal "online" (ws)))
      ;; Not online: no agent state.
      (is (null (ag :phase nil :desired "queued")))
      ;; A Claude session that has reported nothing, and is quiet: unknown.
      (is (equal "unknown" (ag)))
      (is (equal "unknown" (ag :activity (- now 600))))
      ;; What its screen says just changed: working.
      (let ((r (record)))
        (setf (multigr8::session-content-time r) (- now 5))
        (is (equal "working" (multigr8::agent-state r :now now))))
      ;; What it reported.
      (is (equal "working" (ag :hook "working")))
      (is (equal "idle" (ag :hook "finished")))
      (is (equal "awaiting" (ag :hook "needs-input")))
      (is (equal "exited" (ag :hook "failed")))
      (is (equal "awaiting" (ag :hook "working" :approvals (list (cons "pypi.org" now)))))
      ;; A shell: quiet is idle; an exit is an exit.
      (is (equal "idle" (ag :agent "bash" :activity (- now 600))))
      (is (equal "working" (ag :agent "bash" :activity (- now 2))))
      (is (equal "unknown" (ag :agent "bash")))
      (is (equal "exited" (ag :agent "bash" :hook "finished")))
      ;; What its screen says changing just now is output too.
      (let ((r (record :agent "bash")))
        (setf (multigr8::session-content-time r) (- now 3))
        (is (equal "working" (multigr8::agent-state r :now now))))
      ;; For an agent with hooks, tmux's window activity is its interface redrawing.
      (is (equal "unknown" (ag :agent "claude" :activity (- now 2)))))))

(test an-idle-agents-redrawn-interface-isnt-work
  ;; multigr8-dmy.1: Claude at its prompt read Working when its interface redrew.
  (let ((idle (format nil "● Done, the fix is in.~%~%✻ Crunched for 21s · done 5:35 PM~%──────~%❯ ~%──────~%  ⏵⏵ auto mode on (shift+tab to cycle)"))
        (hint (format nil "● Done, the fix is in.~%~%✻ Crunched for 21s · done 5:35 PM~%──────~%❯ ~%──────~%  ? for shortcuts")))
    (is (equal (multigr8::screen-content idle) (multigr8::screen-content hint)))
    (is (not (equal (multigr8::screen-content idle)
                    (multigr8::screen-content (format nil "● Done, the fix is in.~%● Now the tests.")))))))

(test a-sessions-activity-line-skips-the-agents-furniture
  ;; multigr8-dmy.2: cards showed "⏵⏵ auto mode on (shift+tab to cycle)".
  (flet ((line (&rest lines) (multigr8::meaningful-screen-line (format nil "~{~A~^~%~}" lines))))
    (is (equal "● The earlier result still stands: all 17 published advisories are fixed."
               (line "● The earlier result still stands: all 17 published advisories are fixed."
                     ""
                     "✻ Churned for 12s · done 11:58 AM"
                     "────────────────────────────────"
                     "❯ "
                     "────────────────────────────────"
                     "  ⏵⏵ auto mode on (shift+tab to cycle)"
                     "[main] 0:bash*                \"✳ Claude Code\" 11:58 02-Dec-26")))
    (is (equal "  Bash(make check)" (line "  Bash(make check)" "✶ Compiling… (esc to interrupt)" "  ? for shortcuts")))
    (is (equal "$ make test" (line "$ make test" "")))
    ;; Typing at the prompt is not what the agent does.
    (is (equal "Done." (line "Done." "❯ fix the tests please")))
    (is (null (line "" "❯ " "  ⏵⏵ accept edits on (shift+tab to cycle)")))
    ;; Claude Code's prompt is followed by a no-break space.
    (is (equal "Done." (line "Done." (format nil "❯~C" (code-char 160)))))
    (is (equal "Done." (line "Done." (format nil "❯~Cfix it" (code-char 160)))))))

(test a-missions-json-lists-its-work-items
  ;; multigr8-dmy.9: items not started yet are listed by title.
  (let ((json (multigr8::mission-json
               (multigr8::parse-json "{\"metadata\": {\"name\": \"m\"},
                 \"spec\": {\"brief\": \"Fix\", \"strategy\": \"parallel\", \"items\": [\"raft test\", \"wal test\"]}}"))))
    (is (equalp '("raft test" "wal test") (map 'list (lambda (w) (multigr8::jget w "title")) (multigr8::jget json "work"))))
    (is (equalp '("s-m-1" "s-m-2") (map 'list (lambda (w) (multigr8::jget w "session")) (multigr8::jget json "work"))))))

;;; A watch whose connection dies without a word (multigr8-fx2)

(test a-silent-watch-ends
  ;; An API server that opens the watch and then says nothing, as a connection does
  ;; once a sleeping laptop wakes on another network.
  (let* ((listener (usocket:socket-listen "127.0.0.1" 0 :reuse-address t :element-type '(unsigned-byte 8)))
         (port (usocket:get-local-port listener))
         (server (sb-thread:make-thread
                  (lambda ()
                    (let* ((socket (usocket:socket-accept listener))
                           (stream (usocket:socket-stream socket)))
                      (write-sequence (multigr8::utf8 (format nil "HTTP/1.1 200 OK~C~CTransfer-Encoding: chunked~C~C~C~C"
                                                             #\Return #\Newline #\Return #\Newline #\Return #\Newline))
                                      stream)
                      (force-output stream)
                      (sleep 30)
                      (usocket:socket-close socket))))))
    (unwind-protect
         (let* ((multigr8::*watch-grace-seconds* 1)
                (start (get-universal-time))
                (version (multigr8::kube-watch "/api/v1/pods" (constantly nil) :resource-version "7"
                                               :timeout-seconds 1
                                               :kube (multigr8::make-kube :server (format nil "http://127.0.0.1:~D" port)))))
           (is (equal "7" version) "it ends, to be reopened from where it was")
           (is (< (- (get-universal-time) start) 10) "within its timeout and grace"))
      (sb-thread:terminate-thread server)
      (usocket:socket-close listener))))

(test a-made-pod-is-known-at-once
  ;; The GUI learns of a Pod it made from the answer, not only from the watch
  ;; (multigr8-fx2).
  (with-config ()
    (let ((multigr8::*sessions* (make-hash-table :test 'equal))
          (pod (multigr8::obj "metadata" (multigr8::obj "name" "s-a" "labels" (multigr8::obj multigr8::+label-session+ "s-a"))
                              "status" (multigr8::obj "phase" "Pending"))))
      (multigr8::pod-made nil)
      (is (zerop (hash-table-count multigr8::*sessions*)) "one gone again is nothing")
      (multigr8::pod-made pod)
      (is (eq pod (multigr8::session-pod (gethash "s-a" multigr8::*sessions*)))))))

;;; Two installs on one cluster (multigr8-ejs)

(test an-install-names-its-project-namespaces
  (with-config ()
    (is (equal "mg8-notes" (multigr8::project-namespace "notes")) "mg8- by default"))
  (with-config (:project-prefix "mg8-son-")
    (is (equal "mg8-son-notes" (multigr8::project-namespace "notes")))
    (is (<= (length (multigr8::project-namespace (make-string 70 :initial-element #\a))) 63))))

(test an-install-keeps-off-anothers-namespace
  (with-config ()
    (flet ((namespace (&key install from)
             (multigr8::obj "metadata" (multigr8::obj "name" "mg8-notes"
                                                      "labels" (if install (multigr8::obj "multigr8.gr8s.io/install" install) (multigr8::obj))
                                                      "annotations" (if from (multigr8::obj "gr8.gr8s.io/gr8runs-from" from) (multigr8::obj))))))
      (is (null (multigr8::namespace-owner nil)) "none yet: free")
      (is (equal "agents" (multigr8::namespace-owner (namespace :install "agents"))))
      ;; One an older GUI made says whose by whose sessions it lets in.
      (is (equal "son-agents" (multigr8::namespace-owner (namespace :from "son-agents"))))
      (is (equal "son-agents" (multigr8::namespace-owner (namespace :install "son-agents" :from "agents"))))
      (is (null (multigr8::namespace-owner (namespace))) "one nobody claims"))))

(test a-second-install-has-its-own-names
  ;; deploy-instance, rendered: nothing of the first install's namespaces or
  ;; cluster-wide bindings, and its projects named apart (multigr8-859).
  (let ((text (ignore-errors
               (uiop:run-program (list "kubectl" "kustomize"
                                       (namestring (asdf:system-relative-pathname "multigr8" "deploy-instance/")))
                                 :output :string))))
    (if (null text)
        (skip "no kubectl")
        (flet ((has (line) (search (format nil "~A~%" line) text)))
          (is (not (search "multigr8-agents" text)))
          (is (not (has "namespace: multigr8")))
          (is (not (search (format nil "kind: ClusterRoleBinding~%metadata:~%  name: multigr8-capacity") text))
              "its own ClusterRoleBindings; the ClusterRoles are shared")
          (is (has "  name: multigr8-second-capacity"))
          (is (has "  name: multigr8-second-projects"))
          (is (has "  namespace: multigr8-second-agents"))
          (is (has "          value: multigr8-second-agents") "the GUI's sessions' namespace")
          (is (has "          value: http://multigr8-hooks.multigr8-second.svc.cluster.local:8081"))
          (is (has "          value: multigr8-second/multigr8-credentials"))
          (is (has "          value: mg8-second-") "its projects' prefix")
          (is (has "          kubernetes.io/metadata.name: multigr8-second"))
          (is (has "          kubernetes.io/metadata.name: multigr8-second-agents"))
          (is (not (search "local-config" text)) "its names aren't applied")))))

;;; Builds (multigr8-9ko): an image built from the session's workspace, in a Pod
;;; of its own, pushed to the project's path in the registry.

(defmacro with-builds ((&rest options) &body body)
  `(with-config (:build-registry "registry.example:5000" :egress :gr8s ,@options)
     (let ((multigr8::*sessions* (make-hash-table :test 'equal)))
       (setf (gethash "s-a" multigr8::*sessions*) (multigr8::make-session :name "s-a"))
       ,@body)))

(test build-requests
  (with-builds ()
    (let ((request (multigr8::build-request (multigr8::obj "context" "work/app" "name" "myapp" "tag" "dev"
                                                          "file" "deploy/Containerfile"
                                                          "args" (multigr8::arr "VERSION=1.2" "EMPTY=")))))
      (is (equal "work/app" (getf request :context)))
      (is (equal "deploy/Containerfile" (getf request :file)))
      (is (equal '("VERSION=1.2" "EMPTY=") (getf request :args))))
    (is (equal "Containerfile" (getf (multigr8::build-request (multigr8::obj "context" "." "name" "a")) :file)))
    (is (equal "latest" (getf (multigr8::build-request (multigr8::obj "context" "." "name" "a")) :tag)))
    ;; Within the workspace, and nothing a shell or a path could make more of.
    (dolist (bad (list (multigr8::obj "context" "/etc" "name" "a")
                       (multigr8::obj "context" "../x" "name" "a")
                       (multigr8::obj "context" "a/../../x" "name" "a")
                       (multigr8::obj "context" "." "name" "A")
                       (multigr8::obj "context" "." "name" "a/b")
                       (multigr8::obj "context" "." "name" "a" "tag" "x y")
                       (multigr8::obj "context" "." "name" "a" "file" "../Containerfile")
                       (multigr8::obj "context" "." "name" "a" "args" (multigr8::arr "1X=y"))
                       (multigr8::obj "context" "." "name" "a" "args" (multigr8::arr "noequals"))))
      (signals multigr8::bad-request (multigr8::build-request bad)))))

(test builds-from-event-files
  ;; A build asked for in a session's event file (multigr8-9j9.1): the answer, the
  ;; log and the outcome are written back into the session; a bad request is
  ;; answered with why; a line without a proper id is dropped.
  (let ((writes '()) (logs '())
        (multigr8::*hook-lines-dropped* 0))
    (with-functions ((multigr8::write-session-file
                      (lambda (session path text) (push (list session path text) writes)))
                     (multigr8::copy-build-log
                      (lambda (session build path) (push (list session build path) logs)))
                     (multigr8::get-pod
                      (lambda (name)
                        (declare (ignore name))
                        (multigr8::obj "status" (multigr8::obj "phase" "Succeeded" "containerStatuses"
                                                               (vector (multigr8::obj "name" "build" "state"
                                                                                      (multigr8::obj "terminated" (multigr8::obj "message" "r/p/app@sha256:ab" "exitCode" 0))))))))
                     (multigr8::start-build
                      (lambda (session request)
                        (if (equal (multigr8::jget request "name") "bad")
                            (multigr8::bad-request "an image's name is lowercase")
                            (values (format nil "~A-build-xyzab" session) "r/p/app:latest")))))
      (multigr8::build-from-events "s-a" "{\"id\":\"0123456789abcdef\",\"context\":\".\",\"name\":\"app\"}")
      (setf writes (reverse writes))
      (is (equal '("/tmp/multigr8-builds/0123456789abcdef.json" "/tmp/multigr8-builds/0123456789abcdef.outcome")
                 (mapcar #'second writes)))
      (is (every (lambda (w) (equal "s-a" (first w))) writes) "into the session that asked, only")
      (is (search "s-a-build-xyzab" (third (first writes))))
      (is (equal '(("s-a" "s-a-build-xyzab" "/tmp/multigr8-builds/0123456789abcdef.log")) logs))
      (is (search "r/p/app@sha256:ab" (third (second writes))))
      (setf writes '())
      (multigr8::build-from-events "s-a" "{\"id\":\"fedcba9876543210\",\"name\":\"bad\"}")
      (is (equal "/tmp/multigr8-builds/fedcba9876543210.json" (second (first writes))))
      (is (search "lowercase" (third (first writes))))
      (setf writes '())
      (dolist (body '("{\"id\":\"../../etc/x\",\"name\":\"app\"}" "{\"name\":\"app\"}" "not json"))
        (multigr8::build-from-events "s-a" body))
      (is (null writes) "nothing written for a request without a proper id")
      (is (= 3 multigr8::*hook-lines-dropped*)))))

(test builds-belong-to-their-session
  (with-builds ()
    (let ((name (multigr8::build-name "s-a")))
      (is (multigr8::starts-with-p "s-a-build-" name))
      (is (<= (length name) 63))
      (is (equal "s-a" (multigr8::build-session name))))
    (is (null (multigr8::build-session "s-a")) "the session's own Pod is no build")
    (is (null (multigr8::build-session "s-b-build-xyzab")) "nor one of no session")
    (is (null (multigr8::build-session "s-a-build-")))))

(test build-images-go-to-their-project
  (with-builds ()
    (is (equal "registry.example:5000/atgreen-gr8s/myapp:dev"
               (multigr8::build-image (multigr8::obj "project" "atgreen-gr8s") "s-a" "myapp" "dev")))
    (is (equal "registry.example:5000/s-a/myapp:latest"
               (multigr8::build-image (multigr8::obj "project" "") "s-a" "myapp" "latest"))
        "a session in no project, its own path")))

(test builder-pod-is-owned-by-its-sessions-claim
  (with-builds ()
    (let* ((claim (multigr8::obj "metadata" (multigr8::obj "name" "s-a" "uid" "claim-uid")))
           (pod (multigr8::builder-pod "s-a-build-xyzab" "s-a" (multigr8::obj "project" "p" "agent" "claude")
                                     (multigr8::build-request (multigr8::obj "context" "app" "name" "myapp" "tag" "dev"))
                                     "registry.example:5000/p/myapp:dev" nil :claim claim))
           (owner (multigr8::jget pod "metadata" "ownerReferences" 0)))
      (is (equal "PersistentVolumeClaim" (multigr8::jget owner "kind")))
      (is (equal "s-a" (multigr8::jget owner "name")))
      (is (equal "claim-uid" (multigr8::jget owner "uid")))
      (is (equalp (multigr8::jget (multigr8::build-gr8run "s-a-build-xyzab" "s-a" nil nil claim)
                                  "metadata" "ownerReferences" 0)
                  owner)
          "the same owner as its Gr8Run"))))

(test builder-pod
  (with-builds ()
    (let* ((request (multigr8::build-request (multigr8::obj "context" "work/app" "name" "myapp" "tag" "dev"
                                                          "args" (multigr8::arr "V=1"))))
           (pod (multigr8::builder-pod "s-a-build-xyzab" "s-a" (multigr8::obj "project" "p" "agent" "claude")
                                     request "registry.example:5000/p/myapp:dev"
                                     (list (multigr8::env-var "MULTIGR8_REGISTRY_TOKEN" "gr8_stand-in"))))
           (spec (multigr8::jget pod "spec"))
           (container (multigr8::jget spec "containers" 0))
           (context (multigr8::jget container "securityContext"))
           (mounts (coerce (multigr8::jget container "volumeMounts") 'list))
           (labels (multigr8::jget pod "metadata" "labels")))
      ;; Without a claim it names no owner.
      (is (null (multigr8::jget pod "metadata" "ownerReferences")))
      ;; Its own user namespace: root in it is no one on the node.
      (is (eq nil (multigr8::jget spec "hostUsers")))
      (is (eql 0 (multigr8::jget context "runAsUser")))
      (is (eq nil (multigr8::jget context "allowPrivilegeEscalation")))
      (is (equal '("ALL") (coerce (multigr8::jget context "capabilities" "drop") 'list)))
      (is (null (set-difference (coerce (multigr8::jget context "capabilities" "add") 'list)
                                '("SETUID" "SETGID" "SETFCAP" "CHOWN" "DAC_OVERRIDE" "FOWNER" "FSETID" "SYS_CHROOT")
                                :test #'string=))
          "only what Pod Security baseline allows")
      (is (equal "Localhost" (multigr8::jget context "seccompProfile" "type")))
      (is (equal "multigr8/builder.json" (multigr8::jget context "seccompProfile" "localhostProfile")))
      ;; Only the build's directory of the workspace, read-only.
      (let ((workspace (find "workspace" mounts :key (lambda (m) (multigr8::jget m "name")) :test #'equal)))
        (is (equal "work/app" (multigr8::jget workspace "subPath")))
        (is (eq t (multigr8::jget workspace "readOnly"))))
      (is (equal "s-a" (multigr8::jget (find "workspace" (coerce (multigr8::jget spec "volumes") 'list)
                                             :key (lambda (v) (multigr8::jget v "name")) :test #'equal)
                                       "persistentVolumeClaim" "claimName")))
      (is (eq t (multigr8::jget (find "workspace" (coerce (multigr8::jget spec "volumes") 'list)
                                      :key (lambda (v) (multigr8::jget v "name")) :test #'equal)
                                "persistentVolumeClaim" "readOnly")))
      ;; A build of the session's, not the session: the GUI's Pod watch keys on the session label.
      (is (null (multigr8::jget labels multigr8::+label-session+)))
      (is (equal "s-a" (multigr8::jget labels "multigr8.gr8s.io/build-of")))
      ;; Fenced as the session is, by its own Gr8Run.
      (is (equal "s-a-build-xyzab" (multigr8::jget labels multigr8::+gr8-run-label+)))
      (is (equal "true" (multigr8::jget labels "gr8s.io/gr8-ask")))
      (is (equal "Never" (multigr8::jget spec "restartPolicy")))
      (is (eq nil (multigr8::jget spec "automountServiceAccountToken")))
      ;; What the agent asked for reaches buildah as arguments, never through a shell.
      (let ((command (coerce (multigr8::jget container "command") 'list)))
        (is (member "V=1" command :test #'equal))
        (is (not (search "V=1" (third command))) "not in the script"))
      (is (find "MULTIGR8_REGISTRY_TOKEN" (coerce (multigr8::jget container "env") 'list)
                :key (lambda (e) (multigr8::jget e "name")) :test #'equal)))))

(test build-gr8run
  (with-builds ()
    (let* ((run (multigr8::build-gr8run "s-a-build-xyzab" "s-a" '("quay.io" "registry.example:5000")
                                        (list :key "registry" :token "pw" :hosts '("registry.example:5000")
                                              :env "MULTIGR8_REGISTRY_TOKEN" :header "authorization"
                                              :template "{{ .Token }}" :prefix ""
                                              :paths '("=/v2/" "/v2/p/"))
                                        nil))
           (credential (multigr8::jget run "spec" "policy" "credentials" 0)))
      (is (equal "s-a-build-xyzab" (multigr8::jget run "spec" "pod")))
      (is (equal "s-a" (multigr8::jget run "metadata" "labels" "multigr8.gr8s.io/build-of")))
      (is (null (multigr8::jget run "metadata" "labels" multigr8::+label-session+)))
      (is (equal '("quay.io" "registry.example:5000") (coerce (multigr8::jget run "spec" "policy" "hosts") 'list)))
      (is (null (multigr8::jget run "spec" "cluster")) "no project ServiceAccount")
      ;; The push token goes only to the project's own path.
      (is (equal '("=/v2/" "/v2/p/") (coerce (multigr8::jget credential "paths") 'list))))))

(test registry-credential
  (with-builds ()
    (let ((credential (multigr8::registry-credential "p" (multigr8::obj "registry-registry.example" "push:secret"))))
      (is (equal "push" (getf credential :user)))
      (is (equal "secret" (getf credential :token)))
      (is (equal '("registry.example") (getf credential :hosts)) "a host, as gr8s names them, without the port")
      (is (equal '("=/v2/" "/v2/p/") (getf credential :paths))))
    (is (null (multigr8::registry-credential "p" (multigr8::obj))) "none stored: pushes go without")))

(test sessions-know-builds-work
  (flet ((env (pod) (mapcar (lambda (e) (multigr8::jget e "name"))
                            (coerce (multigr8::jget pod "spec" "containers" 0 "env") 'list))))
    (with-config (:egress :gr8s :build-registry "registry.example:5000")
      (is (member "MULTIGR8_BUILDS" (env (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude"))) :test #'equal)
          "also when the session can't reach the GUI: it asks in its event file (multigr8-9j9.1)"))
    (with-config (:egress :gr8s :build-registry "registry.example:5000" :hook-url "http://gui:8081")
      (is (member "MULTIGR8_BUILDS" (env (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude"))) :test #'equal)))
    (with-config (:egress :gr8s)
      (is (not (member "MULTIGR8_BUILDS" (env (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude"))) :test #'equal))
          "not without a registry"))))

;;; Clusters (multigr8-j31)

(defmacro with-two-clusters ((&key (cloud-toolkit nil) (egress :gr8s)) &body body)
  "BODY with a home cluster and a cloud one, each its own kube, and KUBE-REQUEST
answering from OBJECTS, a table of (server path) to object, recording each call in
CALLS as (server method path)."
  `(with-config (:egress ,egress :toolkit ,cloud-toolkit)
     (let* ((home (multigr8::make-cluster :name "home" :kube (multigr8::make-kube :server "https://home")
                                          :config multigr8::*config*))
            (cloud (multigr8::make-cluster :name "cloud" :kube (multigr8::make-kube :server "https://cloud")
                                           :config (multigr8::copy-config multigr8::*config*)
                                           :projects '("placed")))
            (multigr8::*clusters* (list home cloud))
            (multigr8::*kube* (multigr8::cluster-kube home))
            (multigr8::*sessions* (make-hash-table :test 'equal))
            (multigr8::*logins-seen* (make-hash-table :test 'equal))
            (objects (make-hash-table :test 'equal))
            (calls '()))
       (declare (ignorable home cloud))
       (with-functions ((multigr8::kube-request
                         (lambda (method path &key body query content-type kube not-found)
                           (declare (ignore query content-type kube not-found))
                           (let ((key (list (multigr8::kube-server multigr8::*kube*) path)))
                             (push (list (multigr8::kube-server multigr8::*kube*) method path) calls)
                             (cond ((string= method "GET") (gethash key objects))
                                   ((string= method "POST")
                                    (setf (gethash (list (first key) (format nil "~A/~A" path (multigr8::object-name body)))
                                                   objects)
                                          body))
                                   ((string= method "DELETE") (remhash key objects) nil))))))
         ,@body))))

(test projects-are-placed-on-their-cluster
  (with-two-clusters ()
    (is (eq cloud (multigr8::project-cluster "placed")))
    (is (eq home (multigr8::project-cluster "other")))
    (is (eq home (multigr8::project-cluster "")))
    (is (eq home (multigr8::project-cluster nil)))))

(test sessions-belong-to-the-cluster-that-reported-them
  (with-two-clusters ()
    (multigr8::with-cluster (cloud)
      (multigr8::claim-event "ADDED" (multigr8::obj "metadata" (multigr8::obj "name" "s-up" "annotations" (multigr8::obj)))))
    (is (equal "cloud" (multigr8::session-cluster (gethash "s-up" multigr8::*sessions*))))
    (is (eq cloud (multigr8::cluster-of "s-up")))
    (is (eq home (multigr8::cluster-of "s-unknown")) "one it doesn't know: the GUI's own")
    (multigr8::with-cluster (cloud)
      (is (eq cloud (multigr8::cluster-of "s-up-build-abcde")) "but the bound one's, while bound"))
    ;; The cloud can't take a home session over; home takes its own back from the cloud.
    (multigr8::claim-event "ADDED" (multigr8::obj "metadata" (multigr8::obj "name" "s-home" "annotations" (multigr8::obj))))
    (multigr8::with-cluster (cloud)
      (multigr8::claim-event "ADDED" (multigr8::obj "metadata" (multigr8::obj "name" "s-home" "annotations" (multigr8::obj "multigr8.gr8s.io/title" "x"))))
      (multigr8::claim-event "DELETED" (multigr8::obj "metadata" (multigr8::obj "name" "s-home" "annotations" (multigr8::obj)))))
    (is (equal "home" (multigr8::session-cluster (gethash "s-home" multigr8::*sessions*))))
    ;; A relist on the cloud forgets only the cloud's.
    (multigr8::with-cluster (cloud) (multigr8::reset-kind :claim '()))
    (is (null (gethash "s-up" multigr8::*sessions*)))
    (is (gethash "s-home" multigr8::*sessions*))
    ;; While the cloud can't be reached, its sessions are unknown.
    (multigr8::with-cluster (cloud)
      (multigr8::claim-event "ADDED" (multigr8::obj "metadata" (multigr8::obj "name" "s-up" "annotations" (multigr8::obj)))))
    (setf (multigr8::cluster-failure cloud) "refused")
    (is (equal "unknown" (multigr8::workspace-state (gethash "s-up" multigr8::*sessions*))))
    (is (not (equal "unknown" (multigr8::workspace-state (gethash "s-home" multigr8::*sessions*)))))))

(test logins-are-each-clusters-own
  (with-two-clusters ()
    (with-functions ((multigr8::read-login-files
                      (lambda () (let ((files (make-hash-table :test 'equal)))
                                   (setf (gethash "claude" files) "{\"placeholder\":true}")
                                   files))))
      (let ((spec (multigr8::obj "agent" "claude")))
        (is (multigr8::session-login spec) "at home, the stored login")
        (multigr8::with-cluster (cloud)
          (is (null (multigr8::session-login spec)) "on a cluster without its own, none")
          (setf (gethash (list "https://cloud" "/api/v1/namespaces/agents/secrets/multigr8-login-claude") objects)
                (multigr8::obj "metadata" (multigr8::obj "name" "multigr8-login-claude")))
          (clrhash multigr8::*logins-seen*)
          (is (multigr8::session-login spec) "on one holding its own, that"))
        (is (notany (lambda (call) (and (string= (second call) "POST") (search "secrets" (third call)))) calls)
            "no login is copied anywhere")))))

(test the-toolkit-is-copied-to-other-clusters
  (with-two-clusters (:cloud-toolkit "multigr8-toolkit")
    (setf (gethash (list "https://home" "/api/v1/namespaces/agents/configmaps/multigr8-toolkit") objects)
          (multigr8::obj "metadata" (multigr8::obj "name" "multigr8-toolkit")
                         "binaryData" (multigr8::obj "toolkit.txz" "AAAA")))
    (multigr8::ensure-toolkit-here)
    (is (null (remove "POST" calls :key #'second :test-not #'string=)) "nothing to copy at home")
    (multigr8::with-cluster (cloud) (multigr8::ensure-toolkit-here))
    (let ((copy (gethash (list "https://cloud" "/api/v1/namespaces/agents/configmaps/multigr8-toolkit") objects)))
      (is (equal "AAAA" (multigr8::jget copy "binaryData" "toolkit.txz")))
      (setf calls '())
      (multigr8::with-cluster (cloud) (multigr8::ensure-toolkit-here))
      (is (null (remove "POST" calls :key #'second :test-not #'string=)) "not again while it is the same"))
    (setf (gethash "toolkit.txz" (multigr8::jget (gethash (list "https://home" "/api/v1/namespaces/agents/configmaps/multigr8-toolkit") objects) "binaryData")) "BBBB")
    (multigr8::with-cluster (cloud) (multigr8::ensure-toolkit-here))
    (is (equal "BBBB" (multigr8::jget (gethash (list "https://cloud" "/api/v1/namespaces/agents/configmaps/multigr8-toolkit") objects)
                                      "binaryData" "toolkit.txz"))
        "again once it changed")))

(test clusters-files-are-read-strictly
  (with-config ()
    (let ((clusters (multigr8::parse-clusters
                     "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"egress\":\"none\",\"image\":\"i\",\"projects\":[\"p\"]}]"
                     multigr8::*config* :kube-of (lambda (file) (multigr8::make-kube :server file)))))
      (is (= 1 (length clusters)))
      (let ((config (multigr8::cluster-config (first clusters))))
        (is (equal "ns" (multigr8::config-namespace config)))
        (is (eq :none (multigr8::config-egress config)))
        (is (equal "i" (multigr8::config-image config)))
        (is (null (multigr8::config-hook-url config)) "nothing there connects back"))
      (is (equal '("p") (multigr8::cluster-projects (first clusters)))))
    (dolist (bad '("{}" "[{\"name\":\"Cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\"}]"
                   "[{\"name\":\"cloud\",\"namespace\":\"ns\"}]"
                   "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\"}]"
                   "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"hookUrl\":\"x\"}]"
                   "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"egress\":\"open\"}]"
                   "[{\"name\":\"a\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\"},{\"name\":\"a\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\"}]"))
      (signals error (multigr8::parse-clusters bad multigr8::*config*
                                               :kube-of (lambda (file) (multigr8::make-kube :server file)))
        "~A" bad))))

(test clusters-pull-images-as-their-entries-say
  ;; A cluster's Pods pull with its Secrets, and its ECR Secret (multigr8-fa1).
  (with-config ()
    (let* ((cluster (first (multigr8::parse-clusters
                            "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"image\":\"123.dkr.ecr.eu-west-1.amazonaws.com/agent:1\",\"imagePullSecrets\":[\"ghcr-pull\"],\"ecr\":{\"secret\":\"ecr-pull\",\"region\":\"eu-west-1\"}}]"
                            multigr8::*config* :kube-of (lambda (file) (multigr8::make-kube :server file)))))
           (multigr8::*config* (multigr8::cluster-config cluster))
           (pod (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude"))))
      (is (equalp #("ghcr-pull" "ecr-pull")
                  (map 'vector (lambda (s) (multigr8::jget s "name")) (multigr8::jget pod "spec" "imagePullSecrets"))))
      (is (equal "123.dkr.ecr.eu-west-1.amazonaws.com/agent:1" (multigr8::jget pod "spec" "containers" 0 "image")))))
  (with-config ()
    (is (null (multigr8::jget (multigr8::build-pod "s-x" (multigr8::obj "agent" "claude")) "spec" "imagePullSecrets"))
        "none at home unless set")
    (dolist (bad '("[{\"name\":\"c\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"imagePullSecrets\":\"x\"}]"
                   "[{\"name\":\"c\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"imagePullSecrets\":[\"Bad Name\"]}]"
                   "[{\"name\":\"c\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"ecr\":{\"secret\":\"s\"}}]"
                   "[{\"name\":\"c\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\",\"ecr\":{\"secret\":\"s\",\"region\":\"r\",\"role\":\"x\"}}]"))
      (signals error (multigr8::parse-clusters bad multigr8::*config*
                                               :kube-of (lambda (file) (multigr8::make-kube :server file)))
        "~A" bad))))

(test ecr-pull-secrets-are-kept-fresh
  ;; The GUI asks ECR for a token with the cluster's key, writes it as a
  ;; dockerconfigjson Secret there, refreshes it six hours before it ends, and says
  ;; when it couldn't (multigr8-fa1).
  (with-two-clusters ()
    (setf (multigr8::config-ecr (multigr8::cluster-config cloud)) (list :secret "ecr-pull" :region "eu-west-1"))
    (let ((multigr8::*pull-secrets* (make-hash-table :test 'equal))
          (asked '())
          (answer 200)
          (expires (+ (- (get-universal-time) (encode-universal-time 0 0 0 1 1 1970 0)) 43200)))
      (with-functions ((multigr8::read-credentials
                        (lambda () (let ((table (make-hash-table :test 'equal)))
                                     (setf (gethash "ecr-cloud" table) "AKIDEXAMPLE:SECRET")
                                     table)))
                       (multigr8::http-request
                        (lambda (method url &key headers body tls timeout)
                          (declare (ignore body tls timeout))
                          (push (list method url (cdr (assoc "Authorization" headers :test #'string=))
                                      (cdr (assoc "X-Amz-Target" headers :test #'string=)))
                                asked)
                          (values answer nil
                                  (multigr8::utf8
                                   (if (= answer 200)
                                       (format nil "{\"authorizationData\":[{\"authorizationToken\":\"QVdTOnBhc3M=\",\"expiresAt\":~D,\"proxyEndpoint\":\"https://123.dkr.ecr.eu-west-1.amazonaws.com\"}]}" expires)
                                       "{\"message\":\"denied\"}"))))))
        (multigr8::refresh-pull-secrets)
        (destructuring-bind (method url authorization target) (first asked)
          (is (equal "POST" method))
          (is (equal "https://api.ecr.eu-west-1.amazonaws.com/" url))
          (is (search "Credential=AKIDEXAMPLE/" authorization))
          (is (search "/eu-west-1/ecr/aws4_request" authorization))
          (is (search "GetAuthorizationToken" target)))
        (let* ((secret (gethash (list "https://cloud" "/api/v1/namespaces/agents/secrets/ecr-pull") objects))
               (config (multigr8::parse-json (multigr8::from-utf8 (multigr8::base64-decode
                                                                   (multigr8::jget secret "data" ".dockerconfigjson"))))))
          (is (equal "kubernetes.io/dockerconfigjson" (multigr8::jget secret "type")))
          (is (equal "QVdTOnBhc3M=" (multigr8::jget config "auths" "123.dkr.ecr.eu-west-1.amazonaws.com" "auth"))))
        (is (null (remove "https://home" calls :key #'first :test-not #'string=)) "nothing for the home cluster")
        (let ((due (car (gethash "cloud" multigr8::*pull-secrets*))))
          (is (< (abs (- due (+ (get-universal-time) (* 6 3600)))) 120) "due six hours before it ends"))
        (multigr8::refresh-pull-secrets)
        (is (= 1 (length asked)) "not again before then")
        (setf (car (gethash "cloud" multigr8::*pull-secrets*)) 0
              answer 403)
        (multigr8::refresh-pull-secrets)
        (is (search "denied" (multigr8::pull-failure cloud)))
        (is (<= (- (car (gethash "cloud" multigr8::*pull-secrets*)) (get-universal-time)) 60) "tried again within a minute")))))

(test each-cluster-has-its-own-s3
  ;; Another cluster has no S3 unless its entry names one: never the GUI's own
  ;; cluster's; nor its registry (multigr8-7g0).
  (with-config (:s3-endpoint "http://rustfs:9000" :build-registry "registry.example:5000")
    (let ((config (multigr8::cluster-config
                   (first (multigr8::parse-clusters "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"ns\"}]"
                                                    multigr8::*config* :kube-of (lambda (f) (multigr8::make-kube :server f)))))))
      (is (null (multigr8::config-s3-endpoint config)))
      (is (null (multigr8::config-build-registry config)))))
  ;; A cloud provider's: its region, STS, role, a prefix for global bucket names,
  ;; and short keys renewed halfway.
  (with-two-clusters ()
    (setf (multigr8::cluster-config cloud)
          (multigr8::cluster-config
           (first (multigr8::parse-clusters
                   "[{\"name\":\"cloud\",\"kubeconfig\":\"/k\",\"namespace\":\"agents\",\"s3Endpoint\":\"https://s3.eu-west-1.amazonaws.com\",\"s3SessionEndpoint\":\"https://s3.eu-west-1.amazonaws.com\",\"s3StsEndpoint\":\"https://sts.eu-west-1.amazonaws.com\",\"s3Region\":\"eu-west-1\",\"s3RoleArn\":\"arn:aws:iam::123:role/multigr8-session\",\"s3BucketPrefix\":\"acme-\",\"s3KeySeconds\":3600}]"
                   multigr8::*config* :kube-of (lambda (f) (multigr8::make-kube :server f))))))
    (let ((asked '())
          (multigr8::*s3-buckets-made* (make-hash-table :test 'equal))
          (expiration (multigr8::iso-time (+ (get-universal-time) 3600))))
      (with-functions ((multigr8::read-credentials
                        (lambda () (let ((table (make-hash-table :test 'equal)))
                                     (setf (gethash "s3-admin-cloud" table) "AKIDCLOUD:SECRET"
                                           (gethash "s3-access-key" table) "HOMEKEY"
                                           (gethash "s3-secret-key" table) "HOMESECRET")
                                     table)))
                       (multigr8::http-request
                        (lambda (method url &key headers body tls timeout)
                          (declare (ignore tls timeout))
                          (push (list method url (cdr (assoc "Authorization" headers :test #'string=))
                                      (and body (multigr8::from-utf8 body)))
                                asked)
                          (values 200 nil
                                  (multigr8::utf8
                                   (if (search "sts" url)
                                       (format nil "<AssumeRoleResponse><AccessKeyId>ASIA1</AccessKeyId><SecretAccessKey>s</SecretAccessKey><SessionToken>t</SessionToken><Expiration>~A</Expiration></AssumeRoleResponse>" expiration)
                                       ""))))))
        (multigr8::with-cluster (cloud)
          (is (equal "acme-mg8-p" (multigr8::project-bucket "p")))
          (let ((key (multigr8::mint-bucket-key (multigr8::ensure-project-bucket "p") "s-up")))
            (is (equal "ASIA1" (multigr8::jget key "AccessKeyId")))))
        (destructuring-bind (create mint) (reverse asked)
          (is (equal "https://s3.eu-west-1.amazonaws.com/acme-mg8-p" (second create)))
          (is (search "<LocationConstraint>eu-west-1</LocationConstraint>" (fourth create)))
          (is (search "Credential=AKIDCLOUD/" (third create)) "with the cluster's own key")
          (is (search "/eu-west-1/s3/aws4_request" (third create)))
          (is (equal "https://sts.eu-west-1.amazonaws.com/" (second mint)))
          (is (search "/eu-west-1/sts/aws4_request" (third mint)))
          (is (search "RoleArn=arn%3Aaws%3Aiam%3A%3A123%3Arole%2Fmultigr8-session" (fourth mint)))
          (is (search "DurationSeconds=3600" (fourth mint)))
          (is (search "acme-mg8-p" (multigr8::from-utf8 (multigr8::utf8 (fourth mint))))))))))
