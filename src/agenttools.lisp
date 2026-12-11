;;;; Tools for agents (multigr8-cub): what a session's agent may ask of the GUI
;;;; through multigr8-mcp. It may hand the user a file, show an image, ask a
;;;; question and say how far along it is. A request comes on the hook port, at
;;;; /hook/NAME/mcp, or with no hook URL as a line in the session's event file, and
;;;; the answers go back the way it came. What an agent says is untrusted: every
;;;; field is checked and capped, a file is read from its Pod only when the user
;;;; asks for it, and only a path the agent offered.

(in-package #:multigr8)

(defparameter +shared-kept+ 20 "How many offered files and images a session keeps.")
(defparameter +questions-open+ 5 "How many unanswered questions a session may have.")
(defparameter +question-max+ 2000)
(defparameter +option-max+ 120)
(defparameter +options-max+ 6)
(defparameter +note-max+ 500)
(defparameter +status-max+ 200)
(defparameter +path-max+ 4096)
(defparameter +download-max-bytes+ (* 1024 1024 1024))
(defparameter +image-max-bytes+ (* 10 1024 1024))
(defparameter +answer-wait-seconds+ 25
  "How long a hook-port wait for an answer is held open before it says none yet.")
(defparameter +tool-replies+ "/tmp/multigr8-mcp/"
  "Where, with no hook URL, the GUI writes its answers in the session's container.")

;;; Checking what the agent sent

(defun tool-text (value max what &key (required t))
  "VALUE, a string of at most MAX characters with no control characters but
newlines; NIL when it is missing and not REQUIRED."
  (cond ((and (null value) (not required)) nil)
        ((not (stringp value)) (bad-request "~A must be a string" what))
        ((and required (zerop (length (string-trim " " value)))) (bad-request "~A is empty" what))
        ((> (length value) max) (bad-request "~A is longer than ~D characters" what max))
        ((find-if (lambda (c) (and (char< c #\Space) (char/= c #\Newline) (char/= c #\Tab))) value)
         (bad-request "~A has control characters" what))
        (t value)))

(defun tool-path (value)
  "VALUE, an absolute path in the session's container."
  (unless (and (stringp value) (< 1 (length value) +path-max+) (char= (char value 0) #\/)
               (notany (lambda (c) (char< c #\Space)) value))
    (bad-request "path must be an absolute path"))
  value)

(defun tool-count (value what)
  (cond ((null value) nil)
        ((and (integerp value) (<= 0 value 1000000)) value)
        (t (bad-request "~A must be a whole number" what))))

(defun path-name (path)
  "The last part of PATH."
  (let ((slash (position #\/ path :from-end t)))
    (if slash (subseq path (1+ slash)) path)))

(defun download-name (name)
  "NAME as a filename a browser will take as given: letters, digits, dot, dash and
underscore; the rest become underscores."
  (let ((safe (map 'string (lambda (c) (if (or (alphanumericp c) (find c "._-")) c #\_))
                   (remove-if-not (lambda (c) (< (char-code c) 128)) name))))
    (if (or (zerop (length safe)) (every (lambda (c) (char= c #\.)) safe)) "file" safe)))

(defun image-type (octets)
  "The media type of the raster image OCTETS hold, by their first bytes, or NIL:
PNG, JPEG, GIF and WebP only. SVG, which can carry script, is never shown."
  (flet ((starts (&rest bytes)
           (and (>= (length octets) (length bytes))
                (every (lambda (b i) (or (null b) (= b (aref octets i)))) bytes
                       (loop for i below (length bytes) collect i)))))
    (cond ((starts #x89 #x50 #x4E #x47 #x0D #x0A #x1A #x0A) "image/png")
          ((starts #xFF #xD8 #xFF) "image/jpeg")
          ((starts #x47 #x49 #x46 #x38) "image/gif")
          ((starts #x52 #x49 #x46 #x46 nil nil nil nil #x57 #x45 #x42 #x50) "image/webp"))))

;;; A session's tools state

(defun shared-json (item)
  (destructuring-bind (&key id kind path note time) item
    (obj "id" id "kind" kind "name" (path-name path) "path" path "note" (or note :null)
         "time" (iso-time time))))

(defun question-json (question)
  (destructuring-bind (&key id text options time &allow-other-keys) question
    (obj "id" id "text" text "options" (coerce options 'vector) "time" (iso-time time))))

(defun session-status-json (record)
  (let ((status (session-tool-status record)))
    (if status
        (destructuring-bind (&key text done total time) status
          (obj "text" text "done" (or done :null) "total" (or total :null) "time" (iso-time time)))
        :null)))

(defun session-shared (name)
  "What session NAME's agent has offered, newest first."
  (let ((record (session-record name)))
    (coerce (mapcar #'shared-json (and record (with-state (session-shared-items record)))) 'vector)))

(defun find-shared (name id)
  (let ((record (session-record name)))
    (or (and record (with-state (find id (session-shared-items record)
                                      :key (lambda (item) (getf item :id)) :test #'equal)))
        (error 'not-found))))

(defun share (name kind args)
  "Session NAME's agent offers the file ARGS names, as KIND: file or image."
  (let* ((path (tool-path (jget args "path")))
         (note (tool-text (jget args "note") +note-max+ "note" :required nil))
         (id (random-suffix 10))
         (record (session-record name)))
    (updating (record name)
      (setf (session-shared-items record)
            (let ((items (cons (list :id id :kind kind :path path :note note :time (get-universal-time))
                               (session-shared-items record))))
              (subseq items 0 (min (length items) +shared-kept+)))))
    (timeline-add record kind (format nil "~A~@[: ~A~]" (path-name path) note) id)
    (obj "id" id)))

(defun ask (name id args via)
  "Session NAME's agent asks question ID, as ARGS say; VIA is how the answer goes
back, hook or file. Asking again with the same ID is the same question."
  (let ((text (tool-text (jget args "question") +question-max+ "question"))
        (options (let ((options (jget args "options")))
                   (cond ((null options) '())
                         ((and (vectorp options) (<= (length options) +options-max+))
                          (map 'list (lambda (o) (tool-text o +option-max+ "an option")) options))
                         (t (bad-request "options must be at most ~D strings" +options-max+)))))
        (record (session-record name)))
    (unless (build-id-p id) (bad-request "a question needs an id"))
    (let ((new nil))
      (updating (record name)
        (unless (find id (session-questions record) :key (lambda (q) (getf q :id)) :test #'equal)
          (when (>= (length (session-questions record)) +questions-open+)
            (bad-request "~D questions are already waiting" +questions-open+))
          (setf new t
                (session-questions record)
                (append (session-questions record)
                        (list (list :id id :text text :options options :via via
                                    :time (get-universal-time)))))))
      (when new (timeline-add record "question" text)))
    (obj "id" id)))

(defun set-tool-status (name args)
  (let ((text (tool-text (or (jget args "text") "") +status-max+ "text" :required nil))
        (done (tool-count (jget args "done") "done"))
        (total (tool-count (jget args "total") "total")))
    (updating (record name)
      (setf (session-tool-status record)
            (and (plusp (length text))
                 (list :text text :done done :total total :time (get-universal-time)))))
    (obj "ok" t)))

(defun run-tool (name request via)
  "Do what session NAME's agent's REQUEST asks; its answer, a JSON object."
  (let ((args (or (jget request "args") (obj))))
    (unless (hash-table-p args) (bad-request "args must be an object"))
    (let ((tool (jget request "tool")))
      (cond ((equal tool "offer_file") (share name "file" args))
            ((equal tool "show_image") (share name "image" args))
            ((equal tool "ask_user") (ask name (jget request "id") args via))
            ((equal tool "set_status") (set-tool-status name args))
            (t (bad-request "no tool ~S" tool))))))

;;; Answers

(defun answer-question (name id answer)
  "The user answers session NAME's question ID with ANSWER."
  (let* ((answer (tool-text answer +question-max+ "answer"))
         (record (session-record name))
         (question (and record (with-state (find id (session-questions record)
                                                 :key (lambda (q) (getf q :id)) :test #'equal)))))
    (unless question (error 'not-found))
    (updating (record name)
      (setf (session-questions record) (remove question (session-questions record))
            (session-answers record)
            (let ((answers (acons id answer (session-answers record))))
              (subseq answers 0 (min (length answers) 20)))))
    (timeline-add record "answer" answer)
    ;; With no hook URL, the answer goes into its container for multigr8-mcp to read.
    (when (eq (getf question :via) :file)
      (spawn "answer" (lambda ()
                        (write-session-file name (format nil "~A~A.answer.json" +tool-replies+ id)
                                            (to-json (obj "answer" answer))))))
    (obj "ok" t)))

(defun take-answer (name id)
  "The answer to session NAME's question ID, once the user gave it: a string, or
NIL while it is still waiting. :GONE when there is no such question."
  (let ((record (session-record name)))
    (with-state
      (let ((answer (and record (assoc id (session-answers record) :test #'equal))))
        (cond (answer (cdr answer))
              ((and record (find id (session-questions record) :key (lambda (q) (getf q :id)) :test #'equal)) nil)
              (t :gone))))))

(defun wait-for-answer (name id)
  "Session NAME's answer to ID, waiting up to +ANSWER-WAIT-SECONDS+ for it."
  (loop repeat (* 2 +answer-wait-seconds+)
        for answer = (take-answer name id)
        when answer return answer
        do (sleep 0.5)
        finally (return (take-answer name id))))

;;; The hook port

(defun handle-tool-hook (request name id)
  "POST /hook/NAME/mcp runs a tool; GET /hook/NAME/mcp/ID waits for an answer."
  (if (hook-authorized-p request name)
      (let ((method (request-method request)))
        (cond ((and (string= method "POST") (null id))
               (let ((body (ignore-errors (parse-json (from-utf8 (or (request-body request) #()))))))
                 (unless (hash-table-p body) (bad-request "the body is the tool's JSON"))
                 (respond-json request (run-tool name body :hook) :status 201)))
              ((and (string= method "GET") id)
               (let ((answer (wait-for-answer name id)))
                 (cond ((eq answer :gone) (respond-error request 404 "no such question"))
                       (answer (respond-json request (obj "answer" answer)))
                       (t (respond request 204)))))
              (t (respond request 404 :body "not found"))))
      (progn (note-hook-refused)
             (respond request 403 :body "no"))))

(defun tool-from-events (name body)
  "Run the tool session NAME's event BODY asks for, answering in its container."
  (let* ((request (ignore-errors (parse-json body)))
         (id (and (hash-table-p request) (jget request "id"))))
    (if (not (build-id-p id))
        (note-hook-line-dropped)
        (write-session-file name (format nil "~A~A.json" +tool-replies+ id)
                            (to-json (handler-case (run-tool name request :file)
                                       (bad-request (e) (obj "error" (bad-request-message e)))))))))

;;; Handing files to the user

(defun shared-size (name path)
  "The size of PATH in session NAME's container, or NIL when it isn't a readable file."
  (with-session-cluster (name)
    (multiple-value-bind (output failure)
        (exec-run (sessions-namespace) name "agent"
                  (list "sh" "-c" "[ -f \"$1\" ] && [ -r \"$1\" ] && stat -Lc %s -- \"$1\"" "size" path)
                  :max 64)
      (and (null failure) (ignore-errors (parse-integer (string-trim '(#\Newline #\Space) output)))))))

(defun serve-shared (request name id &key view)
  "Send what session NAME's agent offered as ID: as a download, or with VIEW, an
image shown inline when it is one."
  (destructuring-bind (&key kind path &allow-other-keys) (find-shared name id)
    (let ((size (shared-size name path)))
      (cond ((null size) (respond-error request 404 (format nil "~A is no longer there" (path-name path))))
            ((> size (if view +image-max-bytes+ +download-max-bytes+))
             (respond-error request 413 (format nil "~A is too big" (path-name path))))
            (view
             (let* ((octets (with-session-cluster (name)
                              (exec-run (sessions-namespace) name "agent"
                                        (list "sh" "-c" "cat -- \"$1\" 2>/dev/null" "cat" path)
                                        :max +image-max-bytes+ :octets t)))
                    (type (and (equal kind "image") (image-type octets))))
               (if type
                   (respond request 200 :content-type type :body octets
                                        :headers '(("Content-Disposition" . "inline")))
                   (respond-error request 415 "not a PNG, JPEG, GIF or WebP image"))))
            (t (stream-shared request name path size))))))

(defun stream-shared (request name path size)
  "Send PATH, SIZE bytes, from session NAME's container as an attachment."
  (let ((stream (request-stream request))
        (sent 0))
    (write-head stream "HTTP/1.1 200 OK"
                (append `(("Content-Type" . "application/octet-stream")
                          ("Content-Length" . ,size)
                          ("Content-Disposition" . ,(format nil "attachment; filename=\"~A\""
                                                            (download-name (path-name path))))
                          ("Cache-Control" . "no-store")
                          ("Connection" . "close"))
                        +security-headers+))
    (with-session-cluster (name)
      (let ((exec (open-exec (sessions-namespace) name "agent"
                             (list "sh" "-c" "cat -- \"$1\" 2>/dev/null" "cat" path)
                             :stdin nil)))
        (unwind-protect
             (exec-pump exec (lambda (data)
                               (let ((data (if (> (+ sent (length data)) size) (subseq data 0 (- size sent)) data)))
                                 (write-sequence data stream)
                                 (incf sent (length data)))))
          (exec-close exec))))
    (force-output stream)
    200))
