;;;; Logging, strings and small helpers.

(in-package #:multigr8)

(defvar *log-lock* (bt:make-lock "multigr8 log"))

(defun log-message (level control &rest arguments)
  "Write one line to standard error: time, LEVEL and the formatted message."
  (let ((line (format nil "~A ~A ~?" (iso-time) level control arguments)))
    (bt:with-lock-held (*log-lock*)
      (write-line line *error-output*)
      (force-output *error-output*))))

(defmacro log-info (control &rest arguments)
  `(log-message "info" ,control ,@arguments))

(defmacro log-warn (control &rest arguments)
  `(log-message "warn" ,control ,@arguments))

(defun iso-time (&optional (time (get-universal-time)))
  "TIME as an RFC 3339 UTC timestamp."
  (multiple-value-bind (s m h d mo y) (decode-universal-time time 0)
    (format nil "~4,'0D-~2,'0D-~2,'0DT~2,'0D:~2,'0D:~2,'0DZ" y mo d h m s)))

(defun parse-iso-time (string)
  "The universal time of an RFC 3339 UTC timestamp, or NIL."
  (ignore-errors
   (encode-universal-time (parse-integer string :start 17 :end 19)
                          (parse-integer string :start 14 :end 16)
                          (parse-integer string :start 11 :end 13)
                          (parse-integer string :start 8 :end 10)
                          (parse-integer string :start 5 :end 7)
                          (parse-integer string :start 0 :end 4)
                          0)))

(defun utf8 (string)
  (babel:string-to-octets string :encoding :utf-8))

(defun from-utf8 (octets &key (start 0) end)
  (babel:octets-to-string octets :encoding :utf-8 :start start :end end :errorp nil))

(defun starts-with-p (prefix string)
  (and (>= (length string) (length prefix))
       (string= prefix string :end2 (length prefix))))

(defun join (separator strings)
  (format nil (concatenate 'string "~{~A~^" separator "~}") strings))

(defun env (name &optional default)
  (let ((value (uiop:getenv name)))
    (if (and value (plusp (length value))) value default)))

(defun slug (string &key (max 40))
  "STRING as a lowercase name of letters, digits and dashes, at most MAX long:
the stuff of Kubernetes names and git branches."
  (let* ((out (with-output-to-string (s)
                (loop with dash = nil
                      for c across (string-downcase string)
                      do (if (or (char<= #\a c #\z) (char<= #\0 c #\9))
                             (progn (when dash (write-char #\- s)) (setf dash nil)
                                    (write-char c s))
                             (setf dash t)))))
         (out (string-trim "-" (subseq out 0 (min max (length out))))))
    out))

(defun random-suffix (&optional (length 5))
  "LENGTH lowercase letters and digits, from the system's random source."
  (let ((alphabet "bcdfghjklmnpqrstvwxz2456789")
        (bytes (random-bytes length)))
    (map 'string (lambda (b) (char alphabet (mod b (length alphabet)))) bytes)))

(defun shell-quote (string)
  "STRING quoted for a POSIX shell."
  (with-output-to-string (s)
    (write-char #\' s)
    (loop for c across string
          do (if (char= c #\') (write-string "'\\''" s) (write-char c s)))
    (write-char #\' s)))

(defun truncate-string (string max)
  (if (> (length string) max) (subseq string 0 max) string))
