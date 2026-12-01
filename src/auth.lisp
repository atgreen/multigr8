;;;; Login: one user, one password, a signed cookie.
;;;;
;;;; The GUI hands out terminals, so every route but the login page and the
;;;; session hooks needs the cookie, and every state-changing request and
;;;; WebSocket must come from the GUI's own origin.

(in-package #:multigr8)

(defparameter +cookie+ "multigr8")
(defparameter +login-days+ 14)

(defun hash-password (password &key (iterations 210000))
  "The form of PASSWORD that MULTIGR8_PASSWORD_HASH holds."
  (let ((salt (random-bytes 16)))
    (format nil "pbkdf2-sha256$~D$~A$~A" iterations (base64-encode salt :url t)
            (base64-encode (pbkdf2-sha256 password salt :iterations iterations) :url t))))

(defun check-password (password hash)
  (let ((parts (split-sequence:split-sequence #\$ (or hash ""))))
    (and (= 4 (length parts))
         (string= (first parts) "pbkdf2-sha256")
         (let ((iterations (parse-integer (second parts) :junk-allowed t)))
           (and iterations (< 0 iterations 10000000)
                (constant-time-equal (pbkdf2-sha256 password (base64-decode (third parts))
                                                    :iterations iterations)
                                     (base64-decode (fourth parts))))))))

(defun sign (message)
  (base64-encode (hmac-sha256 (config-secret *config*) message) :url t))

(defun make-login-cookie ()
  (let ((message (format nil "user.~D" (+ (get-universal-time) (* +login-days+ 86400)))))
    (format nil "~A.~A" message (sign message))))

(defun valid-login-cookie-p (value)
  (when value
    (let ((dot (position #\. value :from-end t)))
      (and dot
           (let* ((message (subseq value 0 dot))
                  (expiry (parse-integer message :start (1+ (or (position #\. message) -1))
                                                 :junk-allowed t)))
             (and (constant-time-equal (sign message) (subseq value (1+ dot)))
                  expiry (> expiry (get-universal-time))))))))

(defun cookie-header (value &key (max-age (* +login-days+ 86400)) secure)
  (format nil "~A=~A; Path=/; Max-Age=~D; HttpOnly; SameSite=Strict~:[~;; Secure~]"
          +cookie+ value max-age secure))

(defun parse-cookies (header)
  (loop for part in (split-sequence:split-sequence #\; (or header "") :remove-empty-subseqs t)
        for eq = (position #\= part)
        when eq
          collect (cons (string-trim " " (subseq part 0 eq)) (string-trim " " (subseq part (1+ eq))))))

;;; Failed logins slow down, per address.

(defvar *login-failures* (make-hash-table :test 'equal))
(defvar *login-lock* (bt:make-lock "logins"))

(defun login-delay (address)
  (bt:with-lock-held (*login-lock*)
    (let ((entry (gethash address *login-failures*)))
      (if (and entry (< (- (get-universal-time) (cdr entry)) 900))
          (min 30 (expt 2 (min 5 (car entry))))
          0))))

(defun note-login (address ok)
  (bt:with-lock-held (*login-lock*)
    (if ok
        (remhash address *login-failures*)
        (let ((entry (gethash address *login-failures*)))
          (setf (gethash address *login-failures*)
                (cons (1+ (if entry (car entry) 0)) (get-universal-time)))))))
