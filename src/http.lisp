;;;; HTTP/1.1 on binary streams: what both the Kubernetes client and the GUI's
;;;; server need, and no more.

(in-package #:multigr8)

(define-condition http-error (error)
  ((message :initarg :message :reader http-error-message))
  (:report (lambda (c s) (write-string (http-error-message c) s))))

(defconstant +max-line+ 16384)
(defconstant +max-headers+ 200)

(defun read-crlf-line (stream &key (max +max-line+))
  "One line from binary STREAM without its CR LF, as a string; NIL at end of file."
  (let ((buffer (make-array 128 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (loop for byte = (read-byte stream nil nil)
          do (cond ((null byte)
                    (return (and (plusp (length buffer)) (from-utf8 buffer))))
                   ((= byte 10)
                    (let ((end (length buffer)))
                      (when (and (plusp end) (= 13 (aref buffer (1- end))))
                        (decf end))
                      (return (from-utf8 buffer :end end))))
                   ((>= (length buffer) max)
                    (error 'http-error :message "line too long"))
                   (t (vector-push-extend byte buffer))))))

(defun read-headers (stream)
  "The header lines up to the blank one, as an alist of (lowercase-name . value)."
  (loop for count from 0
        for line = (read-crlf-line stream)
        until (or (null line) (zerop (length line)))
        when (> count +max-headers+)
          do (error 'http-error :message "too many headers")
        collect (let ((colon (position #\: line)))
                  (unless colon (error 'http-error :message "bad header line"))
                  (cons (string-downcase (subseq line 0 colon))
                        (string-trim " 	" (subseq line (1+ colon)))))))

(defun header (name headers)
  (cdr (assoc name headers :test #'string-equal)))

(defun write-ascii (string stream)
  (write-sequence (utf8 string) stream))

(defun write-head (stream first-line headers)
  (write-ascii (format nil "~A~C~C" first-line #\Return #\Newline) stream)
  (loop for (name . value) in headers
        when value
          do (write-ascii (format nil "~A: ~A~C~C" name value #\Return #\Newline) stream))
  (write-ascii (format nil "~C~C" #\Return #\Newline) stream))

(defun read-exactly (stream n)
  (let* ((buffer (make-array n :element-type '(unsigned-byte 8)))
         (got (read-sequence buffer stream)))
    (unless (= got n) (error 'http-error :message "connection closed in a body"))
    buffer))

(defun read-chunk (stream)
  "The next chunk of a chunked body, or NIL after the last."
  (let* ((line (or (read-crlf-line stream) (return-from read-chunk nil)))
         (size (parse-integer line :end (or (position #\; line) (length line)) :radix 16)))
    (if (zerop size)
        (progn (read-headers stream) nil)
        (prog1 (read-exactly stream size)
          (read-crlf-line stream)))))

(defun read-body (stream headers &key (max (* 64 1024 1024)))
  "The whole body that HEADERS describe."
  (let ((length (header "content-length" headers)))
    (cond (length
           (let ((n (parse-integer length)))
             (when (> n max) (error 'http-error :message "body too large"))
             (read-exactly stream n)))
          ((string-equal (header "transfer-encoding" headers) "chunked")
           (let ((out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
             (loop for chunk = (read-chunk stream)
                   while chunk
                   do (loop for b across chunk do (vector-push-extend b out))
                      (when (> (length out) max) (error 'http-error :message "body too large")))
             (coerce out '(simple-array (unsigned-byte 8) (*)))))
          (t (make-array 0 :element-type '(unsigned-byte 8))))))

(defun make-line-reader (stream headers)
  "A function returning successive lines of a streamed body (as Kubernetes watches
send them), and NIL at its end."
  (let ((chunked (string-equal (header "transfer-encoding" headers) "chunked"))
        (pending (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (lambda ()
      (loop
        (let ((newline (position 10 pending)))
          (when newline
            (let ((line (from-utf8 pending :end newline)))
              (setf pending (let ((rest (make-array (- (length pending) newline 1)
                                                    :element-type '(unsigned-byte 8)
                                                    :adjustable t :fill-pointer t)))
                              (replace rest pending :start2 (1+ newline))
                              rest))
              (return line))))
        (let ((more (if chunked
                        (read-chunk stream)
                        (let ((byte (read-byte stream nil nil)))
                          (and byte (vector byte))))))
          (unless more
            (return (and (plusp (length pending))
                         (prog1 (from-utf8 pending) (setf (fill-pointer pending) 0)))))
          (loop for b across more do (vector-push-extend b pending)))))))

;;; URLs

(defun url-decode (string &key (plus-is-space t))
  (let ((out (make-array (length string) :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (loop with i = 0
          while (< i (length string))
          do (let ((c (char string i)))
               (cond ((and (char= c #\%) (< (+ i 2) (length string)))
                      (vector-push (parse-integer string :start (1+ i) :end (+ i 3) :radix 16) out)
                      (incf i 3))
                     ((and plus-is-space (char= c #\+))
                      (vector-push 32 out) (incf i))
                     (t (loop for b across (utf8 (string c)) do (vector-push b out))
                        (incf i)))))
    (from-utf8 out)))

(defun url-encode (string)
  (with-output-to-string (s)
    (loop for b across (utf8 string)
          do (if (or (<= 48 b 57) (<= 65 b 90) (<= 97 b 122) (member b '(45 46 95 126)))
                 (write-char (code-char b) s)
                 (format s "%~2,'0X" b)))))

(defun parse-query (string)
  "An alist of the query STRING's parameters."
  (loop for pair in (split-sequence:split-sequence #\& string :remove-empty-subseqs t)
        collect (let ((eq (position #\= pair)))
                  (if eq
                      (cons (url-decode (subseq pair 0 eq)) (url-decode (subseq pair (1+ eq))))
                      (cons (url-decode pair) "")))))

(defun query-string (alist)
  (join "&" (loop for (k . v) in alist
                  collect (format nil "~A=~A" (url-encode k) (url-encode (princ-to-string v))))))

(defun host-header (url)
  "The Host header for URL: its host, with the port when it is not the scheme's own."
  (multiple-value-bind (scheme host port) (parse-url url)
    (let ((host (if (find #\: host) (format nil "[~A]" host) host)))
      (if (= port (if (string= scheme "https") 443 80))
          host
          (format nil "~A:~D" host port)))))

(defun parse-url (url)
  "(values scheme host port path) of an http or https URL."
  (let* ((scheme-end (search "://" url))
         (scheme (string-downcase (subseq url 0 scheme-end)))
         (rest (subseq url (+ 3 scheme-end)))
         (slash (or (position #\/ rest) (length rest)))
         (authority (subseq rest 0 slash))
         (path (if (< slash (length rest)) (subseq rest slash) "/"))
         (colon (position #\: authority :from-end t))
         (bracket (position #\] authority)))
    (if (and colon (or (null bracket) (> colon bracket)))
        (values scheme (string-trim "[]" (subseq authority 0 colon))
                (parse-integer authority :start (1+ colon)) path)
        (values scheme (string-trim "[]" authority)
                (if (string= scheme "https") 443 80) path))))

;;; Client connections

(defstruct tls
  "How to reach a TLS server: CA file, and a client certificate if any."
  ca-file certificate-file key-file)

(defun open-connection (url &key tls (timeout 30))
  "A binary stream to URL's host (TLS for https), and the socket under it."
  (multiple-value-bind (scheme host port) (parse-url url)
    (let* ((socket (usocket:socket-connect host port :element-type '(unsigned-byte 8)
                                                     :timeout timeout :nodelay t))
           (raw (usocket:socket-stream socket)))
      (if (string= scheme "https")
          (handler-bind ((error (lambda (e) (declare (ignore e))
                                  (ignore-errors (usocket:socket-close socket)))))
            (let ((context (cl+ssl:make-context
                            :verify-mode cl+ssl:+ssl-verify-peer+
                            :verify-location (or (and tls (tls-ca-file tls)) :default))))
              (unwind-protect
                   (values
                    (cl+ssl:with-global-context (context)
                      (cl+ssl:make-ssl-client-stream
                       raw :hostname host :verify :required
                           :certificate (and tls (tls-certificate-file tls))
                           :key (and tls (tls-key-file tls))))
                    socket)
                (cl+ssl:ssl-ctx-free context))))
          (values raw socket)))))

(defun http-request (method url &key headers body tls (timeout 30))
  "Send one request on a new connection. Returns (values status headers body)."
  (multiple-value-bind (stream socket) (open-connection url :tls tls :timeout timeout)
    (unwind-protect
         (multiple-value-bind (scheme host port path) (parse-url url)
           (declare (ignore scheme host port))
           (let ((body (and body (octets body))))
             (write-head stream (format nil "~A ~A HTTP/1.1" method path)
                         (append `(("Host" . ,(host-header url)) ("Connection" . "close")
                                   ("Content-Length" . ,(and body (length body))))
                                 headers))
             (when body (write-sequence body stream))
             (force-output stream)
             (multiple-value-bind (status response-headers) (read-status stream)
               (values status response-headers
                       (if (string= method "HEAD")
                           (make-array 0 :element-type '(unsigned-byte 8))
                           (read-body stream response-headers))))))
      (ignore-errors (close stream))
      (ignore-errors (usocket:socket-close socket)))))

(defun read-status (stream)
  "(values status headers) of a response."
  (let ((line (read-crlf-line stream)))
    (unless (and line (starts-with-p "HTTP/1." line))
      (error 'http-error :message (format nil "not an HTTP response: ~S" line)))
    (values (parse-integer line :start 9 :end 12) (read-headers stream))))
