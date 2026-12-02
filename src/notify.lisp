;;;; Telling you a session needs you.
;;;;
;;;; Every open GUI tab gets the change as an event and may show a browser
;;;; notification. For a phone with no tab open, the GUI posts to an ntfy topic,
;;;; or any webhook that takes a plain-text body (NOTIFY-URL).

(in-package #:multigr8)

(defun notification-text (session)
  (let ((title (let ((title (jget session "title")))
                 (if (and title (plusp (length title))) title (jget session "name")))))
    (cond
      ((equal (jget session "state") "finished")
        (values (format nil "~A finished" title)
                (or (jget session "detail") "The agent finished its turn.")))
      ;; A shell gone quiet: its command may have finished (multigr8-6h3).
      ((equal (jget session "state") "idle")
        (values (format nil "~A went quiet" title)
                "No output for a while: at its prompt, or running something silent."))
      (t
        (values (format nil "~A needs you" title)
                (let ((approvals (jlist session "approvals")))
                  (if approvals
                      (format nil "Wants to reach ~{~A~^, ~}" (mapcar (lambda (a) (jget a "host")) approvals))
                      (or (jget session "detail") "The agent is waiting for you."))))))))

(defun notify-session (session)
  "Announce SESSION (its JSON) to tabs and to the configured webhook."
  (multiple-value-bind (title body) (notification-text session)
    (publish "notify" (obj "name" (jget session "name") "title" title "body" body
                           "state" (jget session "state")))
    ;; Phones without ntfy, through their browsers' push services (multigr8-5r0).
    (push-notification title body :url (format nil "/#~A" (jget session "name")) :tag (jget session "name"))
    (when-let (url (config-notify-url *config*))
      (let ((link (and (config-public-url *config*)
                       (format nil "~A/#~A" (string-right-trim "/" (config-public-url *config*))
                               (jget session "name")))))
        (spawn "notify"
               (lambda ()
                 (handler-case
                     (http-request "POST" url
                                   :headers `(("Title" . ,(ascii-header title))
                                              ("Tags" . ,(if (equal (jget session "state") "finished")
                                                             "white_check_mark" "raising_hand"))
                                              ("Click" . ,link)
                                              ("Content-Type" . "text/plain; charset=utf-8"))
                                   :body body :timeout 10)
                   (error (e) (log-warn "notify ~A: ~A" url e)))))))))

(defun notify-operator (title body &key (tags "warning"))
  "Tell the operator something about the GUI itself: tabs, and the webhook."
  (publish "notify" (obj "name" :null "title" title "body" body "state" "alert"))
  (push-notification title body :tag "health")
  (when-let (url (config-notify-url *config*))
    (spawn "notify"
           (lambda ()
             (handler-case
                 (http-request "POST" url
                               :headers `(("Title" . ,(ascii-header title)) ("Tags" . ,tags)
                                          ("Content-Type" . "text/plain; charset=utf-8"))
                               :body body :timeout 10)
               (error (e) (log-warn "notify ~A: ~A" url e)))))))

(defun ascii-header (string)
  "STRING with anything that cannot go in a header line replaced."
  (map 'string (lambda (c) (if (and (<= 32 (char-code c) 126)) c #\?)) string))
