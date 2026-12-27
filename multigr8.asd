;;;; multigr8: a web GUI for running several coding agents on gr8s.

(defsystem "multigr8"
  :description "Run several coding agents at once on a gr8s cluster, from a browser."
  :author "Anthony Green <anthony@atgreen.org>"
  :license "Apache-2.0"
  :version "0.1.0"
  :depends-on ("cl+ssl" "shasht" "usocket" "bordeaux-threads" "babel" "cffi"
               "alexandria" "flexi-streams" "split-sequence" "sb-posix")
  :serial t
  :pathname "src/"
  :components ((:file "package")
               (:file "util")
               (:file "crypto")
               (:file "json")
               (:file "http")
               (:file "websocket")
               (:file "kube")
               (:file "exec")
               (:file "sessions")
               (:file "egress")
               (:file "ssh")
               (:file "state")
               (:file "clusters")
               (:file "registries")
               (:file "builds")
               (:file "s3")
               (:file "usage")
               (:file "capacity")
               (:file "agentsessions")
               (:file "missions")
               (:file "projects")
               (:file "templates")
               (:file "logins")
               (:file "lessons")
               (:file "notify")
               (:file "review")
               (:file "auth")
               (:file "passkeys")
               (:file "webpush")
               (:file "health")
               (:file "hookstream")
               (:file "server")
               (:file "agenttools")
               (:file "main"))
  :in-order-to ((test-op (test-op "multigr8/tests"))))

(defsystem "multigr8/tests"
  :depends-on ("multigr8" "fiveam")
  :serial t
  :pathname "tests/"
  :components ((:file "package")
               (:file "unit")
               (:file "server"))
  :perform (test-op (o c) (symbol-call :multigr8/tests :run-tests)))
