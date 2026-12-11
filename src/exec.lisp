;;;; Exec into a Pod over WebSocket (v5.channel.k8s.io).
;;;;
;;;; Each binary message starts with its channel: 0 stdin, 1 stdout, 2 stderr,
;;;; 3 the command's status (JSON), 4 terminal size (JSON), and in v5, 255 to
;;;; close a channel. Sizes go as {"width": W, "height": H} in lowercase, which
;;;; both kubelets and gr8s read; client-go's capitalized keys reach gr8s as 0x0.

(in-package #:multigr8)

(defconstant +exec-stdin+ 0)
(defconstant +exec-stdout+ 1)
(defconstant +exec-stderr+ 2)
(defconstant +exec-status+ 3)
(defconstant +exec-resize+ 4)
(defconstant +exec-close+ 255)

(defstruct exec
  stream socket protocol
  ;; One OpenSSL connection must not be used by two threads at once, so every
  ;; read and write holds this; a reader holds it only while a frame is ready.
  (lock (bt:make-recursive-lock "exec stream"))
  (closed nil))

(defun exec-path (namespace pod container command &key tty (stdin t))
  (format nil "~A?~A" (ns-path namespace "pods" pod "exec")
          (query-string (append `(("container" . ,container)
                                  ("stdout" . "true")
                                  ("stderr" . ,(if tty "false" "true"))
                                  ("stdin" . ,(if stdin "true" "false"))
                                  ("tty" . ,(if tty "true" "false")))
                                (loop for part in command collect (cons "command" part))))))

(defun open-exec (namespace pod container command &key tty (stdin t) (kube *kube*))
  "Start COMMAND (a list of strings) in POD's CONTAINER; an EXEC to talk to it."
  (let ((path (exec-path namespace pod container command :tty tty :stdin stdin)))
    (multiple-value-bind (stream socket) (open-connection (api-url kube "/") :tls (kube-tls kube))
      (handler-bind ((error (lambda (e) (declare (ignore e))
                              (ignore-errors (close stream))
                              (ignore-errors (usocket:socket-close socket)))))
        (write-head stream (format nil "GET ~A HTTP/1.1" path)
                    (append `(("Host" . ,(host-header (kube-server kube)))
                              ("Upgrade" . "websocket")
                              ("Connection" . "Upgrade")
                              ("Sec-WebSocket-Key" . ,(base64-encode (random-bytes 16)))
                              ("Sec-WebSocket-Version" . "13")
                              ("Sec-WebSocket-Protocol" . "v5.channel.k8s.io, v4.channel.k8s.io"))
                            (kube-headers kube)))
        (force-output stream)
        (multiple-value-bind (status headers) (read-status stream)
          (unless (= status 101)
            (let ((body (ignore-errors (parse-json (read-body stream headers :max 65536)))))
              (error 'kube-error :status status :reason (jget body "reason")
                                 :message (or (jget body "message") "exec refused"))))
          (make-exec :stream stream :socket socket
                     :protocol (header "sec-websocket-protocol" headers)))))))

(defun exec-send (exec channel data)
  (bt:with-recursive-lock-held ((exec-lock exec))
    (unless (exec-closed exec)
      (let* ((data (octets data))
             (message (make-array (1+ (length data)) :element-type '(unsigned-byte 8))))
        (setf (aref message 0) channel)
        (replace message data :start1 1)
        (ws-write-frame (exec-stream exec) +ws-binary+ message :mask t)))))

(defun exec-write (exec data) (exec-send exec +exec-stdin+ data))

(defun exec-resize (exec columns rows)
  (exec-send exec +exec-resize+ (to-json (obj "width" columns "height" rows))))

(defun exec-close-stdin (exec)
  "Tell the command its input has ended (v5 only)."
  (when (equal (exec-protocol exec) "v5.channel.k8s.io")
    (exec-send exec +exec-close+ (vector +exec-stdin+))))

(defun exec-ping (exec)
  (bt:with-recursive-lock-held ((exec-lock exec))
    (unless (exec-closed exec)
      (ws-write-frame (exec-stream exec) +ws-ping+ #() :mask t))))

(defun exec-close (exec)
  (bt:with-recursive-lock-held ((exec-lock exec))
    (unless (exec-closed exec)
      (setf (exec-closed exec) t)
      (ws-close (exec-stream exec) :mask t)))
  (ignore-errors (close (exec-stream exec)))
  (ignore-errors (usocket:socket-close (exec-socket exec))))

(defun exec-status-message (payload)
  "The failure in a status message, or NIL for success."
  (let ((status (ignore-errors (parse-json payload))))
    (unless (equal (jget status "status") "Success")
      (or (jget status "message") "command failed"))))

;; One frame of an exec stream: :output with the data, :status with a failure
;; message (NIL on success), :close, or NIL for a control frame.
(defun exec-read-frame (exec)
  (multiple-value-bind (opcode payload) (ws-read-frame (exec-stream exec))
    (cond ((or (null opcode) (= opcode +ws-close+)) :close)
          ((= opcode +ws-ping+)
           (ws-write-frame (exec-stream exec) +ws-pong+ payload :mask t)
           nil)
          ((and (member opcode (list +ws-binary+ +ws-text+)) (plusp (length payload)))
           (let ((channel (aref payload 0))
                 (data (subseq payload 1)))
             (cond ((member channel (list +exec-stdout+ +exec-stderr+))
                    (values :output data))
                   ((= channel +exec-status+)
                    (values :status (exec-status-message data)))))))))

(defun exec-pump (exec on-output &key (idle-seconds 0.5) on-idle)
  "Read EXEC until it ends, calling ON-OUTPUT with each stdout or stderr octet
vector, and ON-IDLE whenever IDLE-SECONDS pass without any. Returns the failure
message, or NIL when the command succeeded."
  (let ((failure nil))
    (handler-case
        (loop
          (multiple-value-bind (kind value)
              (bt:with-recursive-lock-held ((exec-lock exec))
                (if (exec-closed exec)
                    :close
                    (and (listen (exec-stream exec)) (exec-read-frame exec))))
            (case kind
              (:close (return))
              (:output (when (plusp (length value)) (funcall on-output value)))
              (:status (setf failure value))
              ((nil)
               (unless (usocket:wait-for-input (exec-socket exec) :timeout idle-seconds
                                                                  :ready-only t)
                 (when on-idle (funcall on-idle)))))))
      (error () nil))
    failure))

(defun exec-run (namespace pod container command &key input (kube *kube*) (max (* 32 1024 1024)) octets)
  "Run COMMAND to completion; (values output failure), OUTPUT a string of its
stdout and stderr, or with OCTETS their bytes, FAILURE NIL on success."
  (let ((exec (open-exec namespace pod container command :stdin (and input t) :kube kube))
        (out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)))
    (unwind-protect
         (progn
           (when input
             (exec-write exec input)
             (exec-close-stdin exec))
           (let ((failure (exec-pump exec (lambda (data)
                                            (when (< (length out) max)
                                              (loop for b across data do (vector-push-extend b out)))))))
             (values (if octets (coerce out '(simple-array (unsigned-byte 8) (*))) (from-utf8 out)) failure)))
      (exec-close exec))))
