;;;; The server's front door, on a real socket: login, origins, hooks, files.
;;;; Nothing here reaches a cluster.

(in-package #:multigr8/tests)

(in-suite multigr8)

(defvar *port* nil)

(defmacro with-server (() &body body)
  "Run BODY with a server on a free port. Its settings are global, not bound,
since each connection is served on a thread of its own."
  `(let ((saved (list multigr8::*config* multigr8::*allow-no-login*
                      multigr8::*static-directory* multigr8::*running*)))
     (setf multigr8::*config* (multigr8::make-config
                               :namespace "agents" :secret (multigr8::utf8 "k")
                               :password-hash (multigr8::hash-password "pw" :iterations 1000))
           multigr8::*allow-no-login* nil
           multigr8::*static-directory* (asdf:system-relative-pathname "multigr8" "static/")
           multigr8::*running* t)
     (let* ((listener (multigr8::start-listener "127.0.0.1" 0))
            (*port* (usocket:get-local-port listener)))
       (unwind-protect (progn ,@body)
         (multigr8::stop-listener)
         (destructuring-bind (config no-login static running) saved
           (setf multigr8::*config* config multigr8::*allow-no-login* no-login
                 multigr8::*static-directory* static multigr8::*running* running))))))

(defun request (method path &key headers body)
  (multiple-value-bind (status response-headers response-body)
      (multigr8::http-request method (format nil "http://127.0.0.1:~D~A" *port* path)
                              :headers headers :body body)
    (values status response-headers (multigr8::from-utf8 response-body))))

(defun origin () (format nil "http://127.0.0.1:~D" *port*))

(test login-flow
  (with-server ()
    (multiple-value-bind (status headers) (request "GET" "/")
      (is (= 302 status))
      (is (equal "/static/login.html" (multigr8::header "location" headers))))
    (is (= 401 (request "GET" "/api/config")))
    (is (= 401 (request "GET" "/ws/sessions/s-x/terminal")))
    (is (= 200 (request "GET" "/static/login.html")))
    (is (= 200 (request "GET" "/healthz")))
    ;; A login from another page is refused, whatever the password.
    (is (= 403 (request "POST" "/login" :body "password=pw"
                                        :headers '(("Origin" . "https://evil.example")
                                                   ("Content-Type" . "application/x-www-form-urlencoded")))))
    (multiple-value-bind (status headers)
        (request "POST" "/login" :body "password=wrong"
                                 :headers `(("Origin" . ,(origin))))
      (is (= 302 status))
      (is (search "failed" (multigr8::header "location" headers)))
      (is (null (multigr8::header "set-cookie" headers))))
    (multiple-value-bind (status headers)
        (request "POST" "/login" :body "password=pw" :headers `(("Origin" . ,(origin))))
      (is (= 302 status))
      (let* ((set-cookie (multigr8::header "set-cookie" headers))
             (cookie (subseq set-cookie 0 (position #\; set-cookie))))
        (is (search "HttpOnly" set-cookie))
        (is (search "SameSite=Strict" set-cookie))
        (multiple-value-bind (status headers body) (request "GET" "/api/config" :headers `(("Cookie" . ,cookie)))
          (is (= 200 status))
          (is (search "claude" body))
          (is (search "frame-ancestors 'none'" (multigr8::header "content-security-policy" headers))))
        ;; Logged in, but a state change from another origin is still refused.
        (is (= 403 (request "POST" "/api/sessions" :body "{}"
                                                   :headers `(("Cookie" . ,cookie) ("Origin" . "https://evil.example")))))
        (is (= 403 (request "POST" "/api/sessions" :body "{}" :headers `(("Cookie" . ,cookie)))))
        (is (= 404 (request "POST" "/api/sessions/s-none/stop"
                            :headers `(("Cookie" . ,cookie) ("Origin" . ,(origin))))))))))

(test static-files
  (with-server ()
    (is (/= 200 (request "GET" "/static/..%2Fmultigr8.asd")))
    (is (= 404 (request "GET" "/static/.hidden.js")))
    (is (= 404 (request "GET" "/static/missing.js")))
    (multiple-value-bind (status headers) (request "GET" "/static/app.js")
      (is (= 200 status))
      (is (search "javascript" (multigr8::header "content-type" headers))))))

(test hooks-need-their-token
  (with-server ()
    (progn
      (setf (gethash "s-x" multigr8::*sessions*) (multigr8::make-session :name "s-x"))
      (is (= 403 (request "POST" "/hook/s-x?state=finished")))
      (is (= 403 (request "POST" "/hook/s-x?state=finished"
                          :headers `(("Authorization" . ,(format nil "Bearer ~A" (multigr8::hook-token "s-y")))))))
      (is (= 403 (request "POST" "/hook/s-y?state=finished"
                          :headers `(("Authorization" . ,(format nil "Bearer ~A" (multigr8::hook-token "s-y")))))))
      ;; Builds too (multigr8-9ko): a session starts and follows only its own.
      (is (= 403 (request "POST" "/hook/s-x/builds")))
      (is (= 403 (request "GET" "/hook/s-x/builds/s-x-build-abcde")))
      (is (= 403 (request "GET" "/hook/s-x/builds/s-x-build-abcde/log"
                          :headers `(("Authorization" . ,(format nil "Bearer ~A" (multigr8::hook-token "s-y")))))))
      (remhash "s-x" multigr8::*sessions*))))

(test hook-port-serves-only-hooks
  (with-server ()
    (let* ((hooks (multigr8::start-listener "127.0.0.1" 0 :hooks-only t))
           (*port* (usocket:get-local-port hooks)))
      (is (= 404 (request "GET" "/")))
      (is (= 404 (request "GET" "/static/login.html")))
      (is (= 404 (request "GET" "/api/config")))
      (is (= 200 (request "GET" "/healthz")))
      (is (= 403 (request "POST" "/hook/s-x?state=finished")))
      (is (= 403 (request "POST" "/hook/s-x/builds"))))))
