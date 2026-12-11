;;;; Hook events through the cluster's API (multigr8-ten): with no hook URL, a
;;;; session's multigr8-hook appends each event to a file in its home, one line
;;;; each, and the GUI follows that file with an exec of tail. Nothing in the
;;;; session reaches the GUI, so a session on a cluster the GUI only connects out to
;;;; reports as one beside it does.
;;;;
;;;; A line is "ID STATE BODY": ID the Pod's clock in nanoseconds, taken under the
;;;; file's lock so lines are in order; STATE what the hook was given; BODY its
;;;; event, Base64. Whatever the session writes is untrusted, so a line that is too
;;;; long or not exactly that is dropped and counted, on the health page.

(in-package #:multigr8)

(defparameter +hook-event-states+
  (append +hook-states+ '("activity" "doing" "screen" "spend" "usage" "build" "mcp"))
  "What a line's STATE may be: the hook port's states, and build, a request the
hook port takes at its own path (multigr8-9j9.1).")

(defparameter +hook-line-max+ 32768
  "The longest line read: a 16 KiB body in Base64, with room to spare.")

(defparameter +hook-reconnect-lines+ 1000
  "How far back a reconnecting stream reads, for the events it missed.")

(defun note-hook-line-dropped ()
  (bt:with-lock-held (*health-lock*) (incf *hook-lines-dropped*)))

(defun base64-text-p (string)
  (every (lambda (c) (or (alphanumericp c) (find c "+/="))) string))

(defun parse-hook-line (line)
  "LINE's id, state and body (a string); NIL when it isn't a hook event line."
  (let* ((first-space (position #\Space line))
         (second-space (and first-space (position #\Space line :start (1+ first-space))))
         (id (and first-space (subseq line 0 first-space)))
         (state (and second-space (subseq line (1+ first-space) second-space)))
         (body (and second-space (subseq line (1+ second-space)))))
    (when (and id (< 0 (length id) 21) (every #'digit-char-p id)
               (member state +hook-event-states+ :test #'string=)
               (base64-text-p body)
               (zerop (mod (length body) 4)))
      (let ((octets (ignore-errors (base64-decode body))))
        (when octets
          (let ((text (ignore-errors (from-utf8 octets))))
            (when text (values (parse-integer id) state text))))))))

(defun apply-hook-event (name state body)
  "What session NAME's hook said: STATE, with its event BODY. The hook port and
the event file both come here."
  (cond ((string= state "activity") (record-activity name))
        ((string= state "doing") (record-doing name body))
        ((string= state "screen") (record-screen name body))
        ((string= state "spend")
         (record-spend name body)
         (note-usage body))
        ;; Codex's account usage, from its notify hook (multigr8-dmy.15).
        ((string= state "usage")
         (note-usage body (let ((claim (with-state (session-claim (gethash name *sessions*)))))
                            (or (and claim (annotation claim (note "agent"))) "claude"))))
        (t (record-hook name state (hook-detail state body)))))

(defun hook-line-reader (on-line)
  "A function to give a stream's output to, octets at a time, that calls ON-LINE
with each whole line as a string; a line longer than +HOOK-LINE-MAX+ is dropped."
  (let ((line (make-array 256 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
        (overlong nil))
    (lambda (octets)
      (loop for octet across octets
            do (cond ((/= octet 10)
                      (if (< (length line) +hook-line-max+)
                          (vector-push-extend octet line)
                          (setf overlong t)))
                     (overlong
                      (note-hook-line-dropped)
                      (setf overlong nil (fill-pointer line) 0))
                     (t
                      (let ((text (ignore-errors (from-utf8 line))))
                        (setf (fill-pointer line) 0)
                        (if text (funcall on-line text) (note-hook-line-dropped)))))))))

(defun session-running-p (name)
  (with-state (let ((record (gethash name *sessions*)))
                (and record (session-claim record)
                     (equal "Running" (jget (session-pod record) "status" "phase"))))))

(defun follow-hook-events (name)
  "Follow session NAME's event file while it runs, reconnecting after a dropped
stream. The first connection starts at the file's end: what came before is the
state the Pod's annotations already hold. A reconnection reads back far enough to
find what it missed, by id, so nothing is applied twice."
  (with-session-cluster (name)
    (let ((last-id nil)
          (pause 1))
      (unwind-protect
           (loop while (and *running* (session-running-p name))
                 do (handler-case
                        (let ((exec (open-exec (sessions-namespace) name "agent"
                                               (list "sh" "-c" "exec tail -n \"$1\" -F -- \"$2\" 2>/dev/null"
                                                     "sh" (if last-id (princ-to-string +hook-reconnect-lines+) "0")
                                                     +hook-events-file+)
                                               :stdin nil)))
                          (unless last-id (setf last-id 0))
                          (unwind-protect
                               (exec-pump exec
                                          (hook-line-reader
                                           (lambda (line)
                                             (multiple-value-bind (id state body) (parse-hook-line line)
                                               (cond ((null id) (note-hook-line-dropped))
                                                     ((> id last-id)
                                                      (setf last-id id pause 1)
                                                      (cond ((string= state "build")
                                                             (bt:make-thread (lambda ()
                                                                               (handler-case (build-from-events name body)
                                                                                 (error (e) (log-warn "session ~A: a build: ~A" name e))))
                                                                             :name (format nil "build for ~A" name)))
                                                            ;; A tool's request (multigr8-cub), answered in its container.
                                                            ((string= state "mcp")
                                                             (bt:make-thread (lambda ()
                                                                               (handler-case (tool-from-events name body)
                                                                                 (error (e) (log-warn "session ~A: a tool: ~A" name e))))
                                                                             :name (format nil "tool for ~A" name)))
                                                            (t (handler-case (apply-hook-event name state body)
                                                                 (error () (note-hook-line-dropped))))))))))
                                          :idle-seconds 5
                                          :on-idle (lambda ()
                                                     (unless (and *running* (session-running-p name))
                                                       (exec-close exec))))
                            (exec-close exec)))
                      (error (e) (log-warn "session ~A: its events: ~A" name e)))
                    (when (and *running* (session-running-p name))
                      (sleep pause)
                      (setf pause (min 30 (* 2 pause)))))
        (remhash name *hook-streams*)))))

(defun follow-hook-streams ()
  "Follow the events of every running session not yet followed whose cluster gives
its sessions no hook URL to post to (from housekeeping)."
  (dolist (name (with-state (loop for record being the hash-values of *sessions*
                                  when (and (session-claim record)
                                            (equal "Running" (jget (session-pod record) "status" "phase")))
                                    collect (session-name record))))
    ;; Marked before its thread starts, which unmarks it as it ends.
    (unless (or (gethash name *hook-streams*)
                (with-session-cluster (name) (config-hook-url *config*)))
      (setf (gethash name *hook-streams*) t)
      (bt:make-thread (lambda ()
                        (handler-case (follow-hook-events name)
                          (error (e) (log-warn "session ~A: its events stopped: ~A" name e))))
                      :name (format nil "events ~A" name)))))
