;;;; Health (docs/prd.md, Phase 9; multigr8-666.4): the GUI's own figures, on its
;;;; health page, and an alert through the notification channel when one is bad.

(in-package #:multigr8)

(defvar *health-lock* (bt:make-lock "health"))
(defvar *hook-refusals* '() "When hooks were refused, newest first, for the last minute.")
(defvar *terminals-open* 0)
(defvar *alerted* (make-hash-table :test 'equal) "When each alert was last raised.")
(defvar *health-checked* 0)
(defvar *hook-streams* (make-hash-table :test 'equal :synchronized t)
  "The sessions whose event files are being followed, by name (hookstream.lisp).")
(defvar *hook-lines-dropped* 0 "Event lines dropped since the GUI started: too long or malformed.")

(defparameter *alert-hook-refusals* 30 "Hooks refused in a minute that raise an alert.")
(defparameter *alert-watch-lag* 600 "Seconds a watch may hear nothing before an alert.")
(defparameter +alert-quiet-seconds+ 1800 "An alert is raised again only after this.")

(defun count-since (times since)
  "How many of TIMES are after SINCE."
  (count-if (lambda (time) (> time since)) times))

(defun note-hook-refused ()
  (let ((now (get-universal-time)))
    (bt:with-lock-held (*health-lock*)
      (setf *hook-refusals* (cons now (remove-if (lambda (time) (<= time (- now 60))) *hook-refusals*))))))

(defun count-terminal (delta)
  (bt:with-lock-held (*health-lock*) (incf *terminals-open* delta)))

(defun health-figures ()
  "The GUI's health now."
  (let ((now (get-universal-time)))
    (obj "watches" (coerce (loop for path being the hash-keys of *watch-seen* using (hash-value seen)
                                 collect (obj "path" path "lag" (- now seen)))
                           'vector)
         "terminals" (bt:with-lock-held (*health-lock*) *terminals-open*)
         "eventStreams" (bt:with-lock-held (*subscribers-lock*) (length *subscribers*))
         "heapUsed" (sb-kernel:dynamic-usage)
         "heapSize" (sb-ext:dynamic-space-size)
         "threads" (length (bt:all-threads))
         "sessions" (with-state (hash-table-count *sessions*))
         "hookRefusedPerMinute" (bt:with-lock-held (*health-lock*) (count-since *hook-refusals* (- now 60)))
         "hookStreams" (hash-table-count *hook-streams*)
         ;; Each cluster, whether it answers and whether its pull Secret is fresh (multigr8-j31, -fa1).
         "clusters" (clusters-json)
         "hookLinesDropped" (bt:with-lock-held (*health-lock*) *hook-lines-dropped*))))

(defun health-alerts (figures refusals-limit lag-limit)
  "What is wrong in FIGURES, as (kind . text): too many refused hooks, a heap
nearly full, a cluster's pull Secret that couldn't be refreshed, a watch that has
heard nothing for too long."
  (append
   (let ((refused (jget figures "hookRefusedPerMinute")))
     (and (>= refused refusals-limit)
          (list (cons "hooks" (format nil "~D hook requests refused in the last minute: a session with a wrong token, or someone guessing." refused)))))
   (let ((used (jget figures "heapUsed")) (size (jget figures "heapSize")))
     (and (> used (* 0.9 size))
          (list (cons "memory" (format nil "The GUI's heap is ~D% full." (round (* 100 used) size))))))
   (loop for cluster across (or (jget figures "clusters") #())
         when (stringp (jget cluster "pullFailure"))
           collect (cons (format nil "pulls on ~A" (jget cluster "name"))
                         (format nil "Cluster ~A's image pull Secret couldn't be refreshed: ~A. Its new sessions may not start."
                                 (jget cluster "name") (jget cluster "pullFailure"))))
   (loop for watch across (jget figures "watches")
         when (> (jget watch "lag") lag-limit)
           collect (cons (format nil "watch ~A" (jget watch "path"))
                         (format nil "The watch of ~A has heard nothing for ~D minutes: the GUI may be out of date."
                                 (jget watch "path") (floor (jget watch "lag") 60))))))

(defun check-health ()
  "Every 10 s at most, raise each alert there is cause for, once per half hour."
  (let ((now (get-universal-time)))
    (when (>= (- now *health-checked*) 10)
      (setf *health-checked* now)
      (loop for (kind . text) in (health-alerts (health-figures) *alert-hook-refusals* *alert-watch-lag*)
            unless (< (- now (gethash kind *alerted* 0)) +alert-quiet-seconds+)
              do (setf (gethash kind *alerted*) now)
                 (log-warn "health: ~A" text)
                 (notify-operator "multigr8 needs a look" text)))))
