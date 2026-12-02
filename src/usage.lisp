;;;; Subscription usage: how much of each agent's account's 5-hour and 7-day
;;;; windows its sessions have used (multigr8-6lz.1, multigr8-dmy.15). Agents run on
;;;; subscriptions, so this, not dollars, is what runs out.
;;;;
;;;; Claude Code gives a subscriber's status line rate_limits.five_hour and
;;;; .seven_day, each {used_percentage, resets_at}, which every session's
;;;; multigr8-statusline already sends with its spend. The windows are the
;;;; account's, so every session reports the same ones: the GUI keeps one
;;;; reading of each. Within a window usage only grows, so a lower figure for the
;;;; same window is an idle session's old snapshot, and one for a window that
;;;; ended is older still (as Orca reads them).
;;;;
;;;; Codex records its account's limits in its rollout's token_count events,
;;;; rate_limits.primary and .secondary, each {used_percent, window_minutes,
;;;; resets_at}; its notify hook sends the latest after each turn. A window is
;;;; named by its length.

(in-package #:multigr8)

(defparameter +usage-windows+ '(("five_hour" . "fiveHour") ("seven_day" . "sevenDay"))
  "Claude Code's name of each window, and the GUI's.")

(defparameter +usage-reset-slack+ 60
  "Seconds two reports' reset times may differ by and still be the same window.")

(defparameter +codex-windows+ '((300 . "fiveHour") (10080 . "sevenDay"))
  "The GUI's name of a Codex window, by its length in minutes.")

(defvar *usage* (make-hash-table :test 'equal)
  "Each window's last reading, by (agent window), the window by the GUI's name:
(percent . resets-at), a whole percent and a universal time.")

(defvar *usage-lock* (bt:make-lock "usage"))

(defvar *usage-ceiling* 90
  "The 5-hour usage, in percent, at and above which nothing new starts from the
queue (MULTIGR8_USAGE_CEILING); a mission may set a lower one (multigr8-6lz.2).")

(defun unix-time (seconds)
  (+ seconds (encode-universal-time 0 0 0 1 1 1970 0)))

(defun parse-usage-report (text &optional (agent "claude") (now (get-universal-time)))
  "The windows AGENT's report TEXT gives, as (name percent resets-at) lists."
  (if (equal agent "codex")
      (parse-codex-usage text now)
      (parse-claude-usage text)))

(defun parse-claude-usage (text)
  "The windows Claude Code's status line input TEXT reports; NIL for an API-key
session, or one before its first answer."
  (let ((limits (let ((report (ignore-errors (parse-json text))))
                  (and (hash-table-p report) (jget report "rate_limits")))))
    (when (hash-table-p limits)
      (loop for (key . name) in +usage-windows+
            for window = (gethash key limits)
            for percent = (and (hash-table-p window) (jget window "used_percentage"))
            for resets = (and (hash-table-p window) (jget window "resets_at"))
            when (and (realp percent) (realp resets) (plusp resets))
              collect (list name (round (max 0 percent)) (unix-time (round resets)))))))

(defun parse-codex-usage (text now)
  "The windows a Codex token_count event TEXT reports, those the GUI names; an
older Codex gives the seconds to the reset, counted from NOW."
  (let* ((event (ignore-errors (parse-json text)))
         (limits (and (hash-table-p event)
                      (or (jget event "payload" "rate_limits") (jget event "rate_limits")))))
    (when (hash-table-p limits)
      (loop for key in '("primary" "secondary")
            for window = (gethash key limits)
            for name = (and (hash-table-p window)
                            (cdr (assoc (jget window "window_minutes") +codex-windows+ :test #'eql)))
            for percent = (and name (jget window "used_percent"))
            for resets = (and name (let ((at (jget window "resets_at"))
                                         (in (jget window "resets_in_seconds")))
                                     (cond ((and (realp at) (plusp at)) (unix-time (round at)))
                                           ((realp in) (+ now (round in))))))
            when (and (realp percent) resets)
              collect (list name (round (max 0 percent)) resets)))))

(defun newer-usage-p (stored percent resets now)
  "Whether a report of PERCENT in the window ending at RESETS says more than STORED."
  (or (null stored)
      (<= (cdr stored) now)                                   ; its window ended
      (> resets (+ (cdr stored) +usage-reset-slack+))         ; a later window
      (and (<= (abs (- resets (cdr stored))) +usage-reset-slack+)
           (> percent (car stored)))))

(defun record-usage (text &optional (now (get-universal-time)) (agent "claude"))
  "Keep what AGENT's report TEXT says of its account's windows; true when that
changed the reading."
  (let ((changed nil))
    (bt:with-lock-held (*usage-lock*)
      (loop for (name percent resets) in (parse-usage-report text agent now)
            for key = (list agent name)
            when (and (> resets now) (newer-usage-p (gethash key *usage*) percent resets now))
              do (setf (gethash key *usage*) (cons percent resets) changed t)))
    changed))

(defun usage-json (&optional (now (get-universal-time)))
  "By agent, each window's reading, {percent, resetsAt}, or null once it has reset
or before any; an agent with no live reading isn't listed."
  (let ((json (obj)))
    (bt:with-lock-held (*usage-lock*)
      (loop for (agent name) being the hash-keys of *usage* using (hash-value stored)
            when (> (cdr stored) now)
              do (let ((windows (or (gethash agent json)
                                    (setf (gethash agent json)
                                          (let ((empty (obj)))
                                            (loop for (nil . window) in +usage-windows+
                                                  do (setf (gethash window empty) :null))
                                            empty)))))
                   (setf (gethash name windows)
                         (obj "percent" (car stored) "resetsAt" (iso-time (cdr stored)))))))
    json))

(defun note-usage (text &optional (agent "claude"))
  "Keep a session's report of its account's usage, telling browsers when it moved."
  (when (record-usage text (get-universal-time) agent)
    ;; A new window may let held sessions start.
    (setf *queue-due* t)
    (publish "usage" (usage-json))))

;;; Ceilings (multigr8-6lz.2). Running sessions carry on; the agent itself stops at
;;; the limit. What waits is what hasn't started: the queue starts nothing while the
;;; 5-hour window is at its ceiling, and starts again when the window resets.

(defun effective-ceiling (mission-ceiling &optional (global *usage-ceiling*))
  "The ceiling a mission's sessions wait at: its own when lower than GLOBAL."
  (if (and (realp mission-ceiling) (< mission-ceiling global)) mission-ceiling global))

(defun usage-hold (ceiling &optional (now (get-universal-time)) (agent "claude"))
  "AGENT's 5-hour reading, (percent . resets-at), when it is at or above CEILING; else NIL."
  (let ((reading (bt:with-lock-held (*usage-lock*) (gethash (list agent "fiveHour") *usage*))))
    (and reading (> (cdr reading) now) (>= (car reading) ceiling) reading)))

(defun expire-usage (&optional (now (get-universal-time)))
  "Forget windows that have reset; true when one did, so held sessions may start."
  (bt:with-lock-held (*usage-lock*)
    (let ((ended (loop for name being the hash-keys of *usage* using (hash-value stored)
                       when (<= (cdr stored) now) collect name)))
      (dolist (name ended) (remhash name *usage*))
      (and ended t))))

(defun hold-words (reading ceiling)
  (format nil "holding: 5-hour usage is at ~D%, at or above ~D%, until it resets at ~A UTC"
          (car reading) ceiling (subseq (iso-time (cdr reading)) 11 16)))
