;;;; WebSocket (RFC 6455) frames, for both ends: the browser's terminals, and
;;;; the Kubernetes exec streams the GUI opens.

(in-package #:multigr8)

(defconstant +ws-continuation+ 0)
(defconstant +ws-text+ 1)
(defconstant +ws-binary+ 2)
(defconstant +ws-close+ 8)
(defconstant +ws-ping+ 9)
(defconstant +ws-pong+ 10)

(defparameter +ws-guid+ "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
(defconstant +ws-max-message+ (* 16 1024 1024))

(defun ws-accept-key (key)
  "The Sec-WebSocket-Accept answer to a client's Sec-WebSocket-Key."
  (base64-encode (sha1 (concatenate 'string key +ws-guid+))))

(defun ws-write-frame (stream opcode payload &key mask (fin t))
  "Write one frame. A client MASKs its frames; a server does not."
  (let* ((payload (octets payload))
         (n (length payload))
         (head (make-array 14 :element-type '(unsigned-byte 8) :fill-pointer 0)))
    (vector-push (logior (if fin #x80 0) opcode) head)
    (let ((mask-bit (if mask #x80 0)))
      (cond ((< n 126) (vector-push (logior mask-bit n) head))
            ((< n 65536) (vector-push (logior mask-bit 126) head)
             (vector-push (ldb (byte 8 8) n) head) (vector-push (ldb (byte 8 0) n) head))
            (t (vector-push (logior mask-bit 127) head)
               (loop for shift from 56 downto 0 by 8
                     do (vector-push (ldb (byte 8 shift) n) head)))))
    (if mask
        (let ((key (random-bytes 4))
              (masked (make-array n :element-type '(unsigned-byte 8))))
          (loop for i below 4 do (vector-push (aref key i) head))
          (dotimes (i n) (setf (aref masked i) (logxor (aref payload i) (aref key (mod i 4)))))
          (write-sequence head stream)
          (write-sequence masked stream))
        (progn (write-sequence head stream)
               (write-sequence payload stream)))
    (force-output stream)))

(defun ws-read-frame (stream)
  "(values opcode payload fin) of the next frame; NIL at end of stream."
  (let ((b0 (read-byte stream nil nil)))
    (unless b0 (return-from ws-read-frame nil))
    (let* ((b1 (read-byte stream))
           (fin (logbitp 7 b0))
           (opcode (ldb (byte 4 0) b0))
           (masked (logbitp 7 b1))
           (n (ldb (byte 7 0) b1)))
      (setf n (case n
                (126 (logior (ash (read-byte stream) 8) (read-byte stream)))
                (127 (loop with v = 0 repeat 8 do (setf v (logior (ash v 8) (read-byte stream)))
                           finally (return v)))
                (t n)))
      (when (> n +ws-max-message+)
        (error 'http-error :message "WebSocket frame too large"))
      (let ((key (and masked (read-exactly stream 4)))
            (payload (read-exactly stream n)))
        (when key
          (dotimes (i n) (setf (aref payload i) (logxor (aref payload i) (aref key (mod i 4))))))
        (values opcode payload fin)))))

(defun ws-read-message (stream &key mask-replies)
  "(values opcode payload) of the next data message, answering pings and
assembling fragments on the way; (values :close code) on a close, NIL at end."
  (let ((parts '()) (first-opcode nil))
    (loop
      (multiple-value-bind (opcode payload fin) (ws-read-frame stream)
        (cond ((null opcode) (return nil))
              ((= opcode +ws-ping+)
               (ws-write-frame stream +ws-pong+ payload :mask mask-replies))
              ((= opcode +ws-pong+))
              ((= opcode +ws-close+)
               (return (values :close (if (>= (length payload) 2)
                                          (logior (ash (aref payload 0) 8) (aref payload 1))
                                          1005))))
              (t
               (unless (= opcode +ws-continuation+) (setf first-opcode opcode))
               (push payload parts)
               (when fin
                 (return (values first-opcode
                                 (if (cdr parts)
                                     (apply #'concatenate '(vector (unsigned-byte 8)) (reverse parts))
                                     (car parts)))))))))))

(defun ws-close (stream &key (code 1000) mask)
  (ignore-errors
   (ws-write-frame stream +ws-close+
                   (vector (ldb (byte 8 8) code) (ldb (byte 8 0) code)) :mask mask)))
