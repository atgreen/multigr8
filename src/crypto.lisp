;;;; Hashes, HMAC, random bytes and Base64, from the libcrypto cl+ssl loads.

(in-package #:multigr8)

(cffi:defcfun ("SHA1" %sha1) :pointer (data :pointer) (length :size) (out :pointer))
(cffi:defcfun ("SHA256" %sha256) :pointer (data :pointer) (length :size) (out :pointer))
(cffi:defcfun ("EVP_sha256" %evp-sha256) :pointer)
(cffi:defcfun ("HMAC" %hmac) :pointer
  (md :pointer) (key :pointer) (key-length :int) (data :pointer) (length :size)
  (out :pointer) (out-length :pointer))
(cffi:defcfun ("RAND_bytes" %rand-bytes) :int (out :pointer) (length :int))
(cffi:defcfun ("PKCS5_PBKDF2_HMAC" %pbkdf2) :int
  (password :pointer) (password-length :int) (salt :pointer) (salt-length :int)
  (iterations :int) (md :pointer) (key-length :int) (out :pointer))

(defun octets (data)
  (etypecase data
    (string (utf8 data))
    ((vector (unsigned-byte 8)) data)
    (vector (coerce data '(vector (unsigned-byte 8))))))

(defmacro with-octets ((pointer data) &body body)
  `(let ((%data (octets ,data)))
     (cffi:with-foreign-array (,pointer (if (plusp (length %data)) %data #(0))
                               `(:array :uint8 ,(max 1 (length %data))))
       ,@body)))

(defun digest (function data size)
  (let ((data (octets data)))
    (with-octets (in data)
      (cffi:with-foreign-object (out :uint8 size)
        (funcall function in (length data) out)
        (cffi:foreign-array-to-lisp out `(:array :uint8 ,size)
                                    :element-type '(unsigned-byte 8))))))

(defun sha1 (data) (digest #'%sha1 data 20))
(defun sha256 (data) (digest #'%sha256 data 32))

(defun hmac-sha256 (key data)
  (let ((key (octets key)) (data (octets data)))
    (with-octets (k key)
      (with-octets (d data)
        (cffi:with-foreign-objects ((out :uint8 32) (out-length :uint))
          (%hmac (%evp-sha256) k (length key) d (length data) out out-length)
          (cffi:foreign-array-to-lisp out '(:array :uint8 32)
                                      :element-type '(unsigned-byte 8)))))))

(defun pbkdf2-sha256 (password salt &key (iterations 210000) (length 32))
  (let ((password (octets password)) (salt (octets salt)))
    (with-octets (p password)
      (with-octets (s salt)
        (cffi:with-foreign-object (out :uint8 length)
          (unless (= 1 (%pbkdf2 p (length password) s (length salt) iterations
                                (%evp-sha256) length out))
            (error "PBKDF2 failed"))
          (cffi:foreign-array-to-lisp out `(:array :uint8 ,length)
                                      :element-type '(unsigned-byte 8)))))))

(defun random-bytes (n)
  (cffi:with-foreign-object (out :uint8 n)
    (unless (= 1 (%rand-bytes out n))
      (error "RAND_bytes failed"))
    (cffi:foreign-array-to-lisp out `(:array :uint8 ,n) :element-type '(unsigned-byte 8))))

(defun constant-time-equal (a b)
  "True when octet vectors (or strings) A and B are equal, in time independent of
where they differ."
  (let ((a (octets a)) (b (octets b)))
    (and (= (length a) (length b))
         (zerop (loop with acc = 0
                      for x across a for y across b
                      do (setf acc (logior acc (logxor x y)))
                      finally (return acc))))))

(defun hex (octets)
  (with-output-to-string (s)
    (loop for b across octets do (format s "~(~2,'0x~)" b))))

(defparameter +base64+ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
(defparameter +base64url+ "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

(defun base64-encode (data &key url)
  "DATA (octets or a string) in Base64; URL selects the URL-safe alphabet without
padding."
  (let ((data (octets data))
        (alphabet (if url +base64url+ +base64+)))
    (with-output-to-string (s)
      (loop for i from 0 below (length data) by 3
            do (let* ((n (min 3 (- (length data) i)))
                      (word (logior (ash (aref data i) 16)
                                    (if (> n 1) (ash (aref data (+ i 1)) 8) 0)
                                    (if (> n 2) (aref data (+ i 2)) 0))))
                 (loop for k from 0 to n
                       do (write-char (char alphabet (ldb (byte 6 (- 18 (* 6 k))) word)) s))
                 (unless url
                   (loop repeat (- 3 n) do (write-char #\= s))))))))

(defun base64-decode (string)
  "The octets of STRING in either Base64 alphabet, padded or not."
  (let ((out (make-array (floor (* 3 (length string)) 4)
                         :element-type '(unsigned-byte 8) :fill-pointer 0))
        (bits 0) (count 0))
    (loop for c across string
          for v = (or (position c +base64+)
                      (case c (#\- 62) (#\_ 63)))
          when v
            do (setf bits (logior (ash bits 6) v))
               (incf count 6)
               (when (>= count 8)
                 (decf count 8)
                 (vector-push (ldb (byte 8 count) bits) out)
                 (setf bits (ldb (byte count 0) bits))))
    (coerce out '(simple-array (unsigned-byte 8) (*)))))
