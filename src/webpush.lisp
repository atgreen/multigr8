;;;; Web Push (multigr8-5r0): a notification to a phone with no ntfy app, through
;;;; its browser's push service. The GUI signs each request with VAPID (RFC 8292, an
;;;; ES256 JWT) and encrypts its payload for the subscription (RFC 8291, aes128gcm).
;;;; Its VAPID key is derived from the GUI's own secret, so there is no new secret to
;;;; keep and its public half doesn't change across restarts. Subscriptions are kept
;;;; in the cluster, in the ConfigMap multigr8-push, signed as passkeys are.

(in-package #:multigr8)

;;; libcrypto: P-256 keys from a scalar, ECDH, ES256 signing, AES-128-GCM

(cffi:defcfun ("d2i_AutoPrivateKey" %d2i-auto-private-key) :pointer (a :pointer) (pp :pointer) (length :long))
(cffi:defcfun ("i2d_PUBKEY" %i2d-pubkey) :int (key :pointer) (pp :pointer))
(cffi:defcfun ("EVP_DigestSignInit" %evp-digest-sign-init) :int
  (ctx :pointer) (pctx :pointer) (md :pointer) (engine :pointer) (key :pointer))
(cffi:defcfun ("EVP_DigestSign" %evp-digest-sign) :int
  (ctx :pointer) (sig :pointer) (sig-length :pointer) (data :pointer) (length :size))
(cffi:defcfun ("EVP_PKEY_CTX_new" %evp-pkey-ctx-new) :pointer (key :pointer) (engine :pointer))
(cffi:defcfun ("EVP_PKEY_CTX_free" %evp-pkey-ctx-free) :void (ctx :pointer))
(cffi:defcfun ("EVP_PKEY_derive_init" %evp-pkey-derive-init) :int (ctx :pointer))
(cffi:defcfun ("EVP_PKEY_derive_set_peer" %evp-pkey-derive-set-peer) :int (ctx :pointer) (peer :pointer))
(cffi:defcfun ("EVP_PKEY_derive" %evp-pkey-derive) :int (ctx :pointer) (key :pointer) (length :pointer))
(cffi:defcfun ("EVP_CIPHER_CTX_new" %evp-cipher-ctx-new) :pointer)
(cffi:defcfun ("EVP_CIPHER_CTX_free" %evp-cipher-ctx-free) :void (ctx :pointer))
(cffi:defcfun ("EVP_aes_128_gcm" %evp-aes-128-gcm) :pointer)
(cffi:defcfun ("EVP_EncryptInit_ex" %evp-encrypt-init) :int
  (ctx :pointer) (cipher :pointer) (engine :pointer) (key :pointer) (iv :pointer))
(cffi:defcfun ("EVP_EncryptUpdate" %evp-encrypt-update) :int
  (ctx :pointer) (out :pointer) (out-length :pointer) (in :pointer) (in-length :int))
(cffi:defcfun ("EVP_EncryptFinal_ex" %evp-encrypt-final) :int (ctx :pointer) (out :pointer) (out-length :pointer))
(cffi:defcfun ("EVP_CIPHER_CTX_ctrl" %evp-cipher-ctx-ctrl) :int (ctx :pointer) (type :int) (arg :int) (ptr :pointer))

(defparameter +p256-order+
  #xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551)

(defun p256-scalar (octets)
  "A P-256 private key (32 octets) from any 32 octets, folded into [1, n-1]."
  (let ((d (1+ (mod (loop for b across octets for v = b then (logior (ash v 8) b) finally (return v))
                    (1- +p256-order+)))))
    (let ((out (make-array 32 :element-type '(unsigned-byte 8))))
      (dotimes (i 32 out) (setf (aref out i) (ldb (byte 8 (* 8 (- 31 i))) d))))))

(defmacro with-p256-key ((key scalar) &body body)
  "Bind KEY to an EVP_PKEY for private SCALAR (its SEC1 DER, from which libcrypto
computes the public point)."
  (let ((der (gensym)) (cursor (gensym)) (bytes (gensym)))
    `(let ((,bytes (concatenate '(vector (unsigned-byte 8)) (unhex "30310201010420") ,scalar
                                (unhex "a00a06082a8648ce3d030107"))))
       (with-octets (,der ,bytes)
         (cffi:with-foreign-object (,cursor :pointer)
           (setf (cffi:mem-ref ,cursor :pointer) ,der)
           (let ((,key (%d2i-auto-private-key (cffi:null-pointer) ,cursor (length ,bytes))))
             (when (cffi:null-pointer-p ,key) (error "libcrypto refused a P-256 key"))
             (unwind-protect (progn ,@body) (%evp-pkey-free ,key))))))))

(defun p256-public-point (scalar)
  "The public point (04 || x || y) of private SCALAR."
  (with-p256-key (key scalar)
    (cffi:with-foreign-object (cursor :pointer)
      (let ((length (%i2d-pubkey key (cffi:null-pointer))))
        (cffi:with-foreign-object (buffer :uint8 length)
          (setf (cffi:mem-ref cursor :pointer) buffer)
          (%i2d-pubkey key cursor)
          (let ((spki (make-array length :element-type '(unsigned-byte 8))))
            (dotimes (i length) (setf (aref spki i) (cffi:mem-aref buffer :uint8 i)))
            (subseq spki (- length 65))))))))

(defmacro with-public-key ((key point) &body body)
  (let ((der (gensym)) (cursor (gensym)) (spki (gensym)))
    `(let ((,spki (concatenate '(vector (unsigned-byte 8)) +p256-spki-prefix+ ,point)))
       (with-octets (,der ,spki)
         (cffi:with-foreign-object (,cursor :pointer)
           (setf (cffi:mem-ref ,cursor :pointer) ,der)
           (let ((,key (%d2i-pubkey (cffi:null-pointer) ,cursor (length ,spki))))
             (when (cffi:null-pointer-p ,key) (error "not a P-256 point"))
             (unwind-protect (progn ,@body) (%evp-pkey-free ,key))))))))

(defun ecdh (scalar peer-point)
  "The ECDH secret of private SCALAR and PEER-POINT (04 || x || y)."
  (with-p256-key (key scalar)
    (with-public-key (peer peer-point)
      (let ((ctx (%evp-pkey-ctx-new key (cffi:null-pointer))))
        (unwind-protect
             (cffi:with-foreign-object (length :size)
               (unless (and (= 1 (%evp-pkey-derive-init ctx)) (= 1 (%evp-pkey-derive-set-peer ctx peer))
                            (= 1 (%evp-pkey-derive ctx (cffi:null-pointer) length)))
                 (error "ECDH failed"))
               (cffi:with-foreign-object (out :uint8 (cffi:mem-ref length :size))
                 (unless (= 1 (%evp-pkey-derive ctx out length)) (error "ECDH failed"))
                 (let ((secret (make-array (cffi:mem-ref length :size) :element-type '(unsigned-byte 8))))
                   (dotimes (i (length secret) secret) (setf (aref secret i) (cffi:mem-aref out :uint8 i))))))
          (%evp-pkey-ctx-free ctx))))))

(defun der-signature-raw (der)
  "An ECDSA signature's DER (SEQUENCE of two INTEGERs) as r || s, 32 octets each."
  (flet ((integer-at (at)
           (unless (= 2 (aref der at)) (error "not an ECDSA signature"))
           (let* ((length (aref der (1+ at)))
                  (bytes (subseq der (+ at 2) (+ at 2 length)))
                  (bytes (if (and (> (length bytes) 32) (zerop (aref bytes 0))) (subseq bytes (- (length bytes) 32)) bytes)))
             (values (concatenate '(vector (unsigned-byte 8)) (make-array (- 32 (length bytes)) :initial-element 0) bytes)
                     (+ at 2 length)))))
    (multiple-value-bind (r next) (integer-at 2)
      (concatenate '(vector (unsigned-byte 8)) r (integer-at next)))))

(defun raw-signature-der (raw)
  "r || s as an ECDSA signature's DER."
  (flet ((der-integer (bytes)
           (let* ((start (or (position-if #'plusp bytes) 31))
                  (bytes (subseq bytes start))
                  (bytes (if (>= (aref bytes 0) #x80) (concatenate '(vector (unsigned-byte 8)) #(0) bytes) bytes)))
             (concatenate '(vector (unsigned-byte 8)) (vector 2 (length bytes)) bytes))))
    (let ((body (concatenate '(vector (unsigned-byte 8)) (der-integer (subseq raw 0 32)) (der-integer (subseq raw 32)))))
      (concatenate '(vector (unsigned-byte 8)) (vector #x30 (length body)) body))))

(defun es256-sign (scalar message)
  "MESSAGE signed with private SCALAR, as JOSE has it: r || s."
  (with-p256-key (key scalar)
    (let ((ctx (%evp-md-ctx-new)))
      (unwind-protect
           (with-octets (data message)
             (cffi:with-foreign-object (length :size)
               (setf (cffi:mem-ref length :size) 80)
               (cffi:with-foreign-object (sig :uint8 80)
                 (unless (and (= 1 (%evp-digest-sign-init ctx (cffi:null-pointer) (%evp-sha256) (cffi:null-pointer) key))
                              (= 1 (%evp-digest-sign ctx sig length data (length (octets message)))))
                   (error "ES256 signing failed"))
                 (let ((der (make-array (cffi:mem-ref length :size) :element-type '(unsigned-byte 8))))
                   (dotimes (i (length der)) (setf (aref der i) (cffi:mem-aref sig :uint8 i)))
                   (der-signature-raw der)))))
        (%evp-md-ctx-free ctx)))))

(defun aes-128-gcm-encrypt (key iv plaintext)
  "PLAINTEXT under AES-128-GCM with KEY and the 12-octet IV: ciphertext || tag."
  (let ((ctx (%evp-cipher-ctx-new)))
    (unwind-protect
         (with-octets (k key)
           (with-octets (n iv)
             (with-octets (in plaintext)
               (cffi:with-foreign-objects ((out :uint8 (+ 16 (length plaintext))) (length :int) (tag :uint8 16))
                 (unless (and (= 1 (%evp-encrypt-init ctx (%evp-aes-128-gcm) (cffi:null-pointer) k n))
                              (= 1 (%evp-encrypt-update ctx out length in (length plaintext))))
                   (error "AES-GCM failed"))
                 (let ((written (cffi:mem-ref length :int)))
                   (unless (= 1 (%evp-encrypt-final ctx (cffi:inc-pointer out written) length)) (error "AES-GCM failed"))
                   (incf written (cffi:mem-ref length :int))
                   ;; EVP_CTRL_GCM_GET_TAG
                   (unless (= 1 (%evp-cipher-ctx-ctrl ctx #x10 16 tag)) (error "AES-GCM tag failed"))
                   (let ((result (make-array (+ written 16) :element-type '(unsigned-byte 8))))
                     (dotimes (i written) (setf (aref result i) (cffi:mem-aref out :uint8 i)))
                     (dotimes (i 16 result) (setf (aref result (+ written i)) (cffi:mem-aref tag :uint8 i)))))))))
      (%evp-cipher-ctx-free ctx))))

(defun hkdf (salt ikm info length)
  "HKDF-SHA-256 (RFC 5869)."
  (let* ((prk (hmac-sha256 salt ikm))
         (out (make-array 0 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0))
         (previous (make-array 0 :element-type '(unsigned-byte 8))))
    (loop for i from 1
          while (< (length out) length)
          do (setf previous (hmac-sha256 prk (concatenate '(vector (unsigned-byte 8)) previous (octets info) (vector i))))
             (loop for b across previous do (vector-push-extend b out)))
    (coerce (subseq out 0 length) '(simple-array (unsigned-byte 8) (*)))))

;;; VAPID: the GUI's key, from its secret

(defun vapid-scalar () (p256-scalar (hmac-sha256 (config-secret *config*) "multigr8 web push vapid key")))

(defun vapid-public-key ()
  "The applicationServerKey browsers subscribe with."
  (base64-encode (p256-public-point (vapid-scalar)) :url t))

(defun vapid-authorization (endpoint &optional (now (get-universal-time)))
  "The Authorization header for a push to ENDPOINT: a JWT for its origin, good for
12 hours, signed with the VAPID key."
  (multiple-value-bind (scheme host port) (parse-url endpoint)
    (let* ((audience (format nil "~A://~A~:[~;:~:*~D~]" scheme host
                             (and port (not (member port '(80 443))) port)))
           (subject (let ((url (config-public-url *config*)))
                      (if (and url (starts-with-p "https://" url)) url "mailto:multigr8@localhost")))
           (input (format nil "~A.~A"
                          (base64-encode (to-json (obj "typ" "JWT" "alg" "ES256")) :url t)
                          (base64-encode (to-json (obj "aud" audience "exp" (+ (- now (encode-universal-time 0 0 0 1 1 1970 0)) 43200)
                                                       "sub" subject))
                                         :url t))))
      (format nil "vapid t=~A.~A, k=~A" input (base64-encode (es256-sign (vapid-scalar) input) :url t)
              (vapid-public-key)))))

;;; RFC 8291: the payload, encrypted for one subscription

(defun webpush-encrypt (payload ua-public auth &key (as-scalar (p256-scalar (random-bytes 32))) (salt (random-bytes 16)))
  "PAYLOAD encrypted for the browser whose key is UA-PUBLIC (65 octets) and auth
secret AUTH: the aes128gcm body, one record."
  (let* ((as-public (p256-public-point as-scalar))
         (shared (ecdh as-scalar ua-public))
         (ikm (hkdf auth shared (concatenate '(vector (unsigned-byte 8)) (octets "WebPush: info") #(0) ua-public as-public) 32))
         (cek (hkdf salt ikm (concatenate '(vector (unsigned-byte 8)) (octets "Content-Encoding: aes128gcm") #(0)) 16))
         (nonce (hkdf salt ikm (concatenate '(vector (unsigned-byte 8)) (octets "Content-Encoding: nonce") #(0)) 12))
         ;; The last record's padding delimiter is 2.
         (ciphertext (aes-128-gcm-encrypt cek nonce (concatenate '(vector (unsigned-byte 8)) (octets payload) #(2)))))
    (concatenate '(vector (unsigned-byte 8)) salt #(0 0 16 0) (vector 65) as-public ciphertext)))

;;; Subscriptions, kept signed in the ConfigMap multigr8-push

(defparameter +push-config-map+ "multigr8-push")
(defparameter +push-max+ 20 "Subscriptions kept, the newest.")

(defun push-path () (ns-path (sessions-namespace) "configmaps" +push-config-map+))

(defun read-push-subscriptions ()
  (with-home
    (let ((data (handler-case (jget (kube-request "GET" (push-path)) "data")
                  (kube-error (e) (if (eql 404 (kube-error-status e)) nil (error e))))))
      (when (hash-table-p data)
        (let ((json (jget data "subscriptions")) (mac (jget data "mac")))
          (if (and (stringp json) (stringp mac) (constant-time-equal (sign json) mac))
              (jlist (obj "list" (parse-json json)) "list")
              (progn (log-warn "web push: the stored subscriptions aren't signed by this GUI; ignoring them") nil)))))))

(defun write-push-subscriptions (subscriptions)
  (with-home
    (let* ((json (to-json (coerce subscriptions 'vector)))
           (data (obj "subscriptions" json "mac" (sign json))))
      (handler-case (kube-merge-patch (push-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +push-config-map+
                                                   "labels" (obj "app.kubernetes.io/managed-by" "multigr8"))
                                   "data" data)))))))

(defvar *push-insecure* nil "Allow http push endpoints: for tests (MULTIGR8_PUSH_INSECURE).")

(defun validate-subscription (subscription)
  "A browser's PushSubscription, as {endpoint, p256dh, auth}; BAD-REQUEST unless its
endpoint is https (the GUI posts to it) and its keys are the right sizes."
  (let ((endpoint (jget subscription "endpoint"))
        (p256dh (ignore-errors (base64-decode (jget subscription "keys" "p256dh"))))
        (auth (ignore-errors (base64-decode (jget subscription "keys" "auth")))))
    (unless (and (stringp endpoint) (< (length endpoint) 2000)
                 (or (starts-with-p "https://" endpoint) (and *push-insecure* (starts-with-p "http://" endpoint))))
      (bad-request "a push subscription's endpoint is an https URL"))
    (unless (and p256dh (= 65 (length p256dh)) (= 4 (aref p256dh 0)) auth (= 16 (length auth)))
      (bad-request "a push subscription needs its p256dh and auth keys"))
    (obj "endpoint" endpoint "p256dh" (base64-encode p256dh :url t) "auth" (base64-encode auth :url t)
         "added" (iso-time))))

(defun add-push-subscription (subscription)
  (let* ((sub (validate-subscription subscription))
         (others (remove (jget sub "endpoint") (read-push-subscriptions)
                         :key (lambda (s) (jget s "endpoint")) :test #'equal)))
    (write-push-subscriptions (last (append others (list sub)) +push-max+))
    (obj "subscribed" t)))

(defun remove-push-subscription (endpoint)
  (write-push-subscriptions (remove endpoint (read-push-subscriptions) :key (lambda (s) (jget s "endpoint")) :test #'equal))
  (obj "unsubscribed" t))

;;; Sending

(defun send-push (subscription payload)
  "Push PAYLOAD (a string) to SUBSCRIPTION; its HTTP status."
  (let ((endpoint (jget subscription "endpoint")))
    (values (http-request "POST" endpoint
                          :headers `(("Authorization" . ,(vapid-authorization endpoint))
                                     ("TTL" . "86400") ("Urgency" . "high")
                                     ("Content-Encoding" . "aes128gcm")
                                     ("Content-Type" . "application/octet-stream"))
                          :body (webpush-encrypt payload (base64-decode (jget subscription "p256dh"))
                                                 (base64-decode (jget subscription "auth")))
                          :timeout 10))))

(defun push-notification (title body &key (url "/") tag)
  "Push a notification to every subscribed browser, in the background; drop the
subscriptions their push service says are gone."
  (spawn "web push"
         (lambda ()
           (let ((payload (to-json (obj "title" title "body" body "url" url "tag" (or tag :null))))
                 (gone '()))
             (dolist (sub (ignore-errors (read-push-subscriptions)))
               (handler-case
                   (let ((status (send-push sub payload)))
                     (cond ((member status '(404 410)) (push (jget sub "endpoint") gone))
                           ((not (<= 200 status 299)) (log-warn "web push ~A: ~D" (jget sub "endpoint") status))))
                 (error (e) (log-warn "web push: ~A" e))))
             (when gone
               (ignore-errors
                (write-push-subscriptions (remove-if (lambda (s) (member (jget s "endpoint") gone :test #'equal))
                                                     (read-push-subscriptions)))))))))
