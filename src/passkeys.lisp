;;;; Passkeys (multigr8-uss): WebAuthn login beside the password, the design's first
;;;; choice. The checks are the spec's (Web Authentication, Level 2, 7.1 and 7.2) for
;;;; ES256 credentials with "none" attestation: the browser's client data names the
;;;; ceremony, our challenge and our origin; the authenticator's data names our RP ID
;;;; and a user's presence; for a login, its signature verifies with the key stored
;;;; when the passkey was added. Verification is libcrypto's, which cl+ssl loads.

(in-package #:multigr8)

(defun unhex (string)
  (let ((out (make-array (floor (length string) 2) :element-type '(unsigned-byte 8))))
    (dotimes (i (length out) out)
      (setf (aref out i) (parse-integer string :start (* 2 i) :end (+ 2 (* 2 i)) :radix 16)))))

;;; ES256

(cffi:defcfun ("d2i_PUBKEY" %d2i-pubkey) :pointer (a :pointer) (pp :pointer) (length :long))
(cffi:defcfun ("EVP_PKEY_free" %evp-pkey-free) :void (key :pointer))
(cffi:defcfun ("EVP_MD_CTX_new" %evp-md-ctx-new) :pointer)
(cffi:defcfun ("EVP_MD_CTX_free" %evp-md-ctx-free) :void (ctx :pointer))
(cffi:defcfun ("EVP_DigestVerifyInit" %evp-digest-verify-init) :int
  (ctx :pointer) (pctx :pointer) (md :pointer) (engine :pointer) (key :pointer))
(cffi:defcfun ("EVP_DigestVerify" %evp-digest-verify) :int
  (ctx :pointer) (sig :pointer) (sig-length :size) (data :pointer) (length :size))

(defparameter +p256-spki-prefix+
  (unhex "3059301306072a8648ce3d020106082a8648ce3d030107034200")
  "A P-256 SubjectPublicKeyInfo up to its point.")

(defun es256-verify (x y message signature)
  "True when SIGNATURE (DER, as WebAuthn gives it) is MESSAGE's, by the P-256 key
at point X, Y."
  (and (= 32 (length x)) (= 32 (length y))
       (let ((spki (concatenate '(vector (unsigned-byte 8)) +p256-spki-prefix+ #(4) x y)))
         (with-octets (der spki)
           (cffi:with-foreign-object (cursor :pointer)
             (setf (cffi:mem-ref cursor :pointer) der)
             (let ((key (%d2i-pubkey (cffi:null-pointer) cursor (length spki))))
               (unless (cffi:null-pointer-p key)
                 (let ((ctx (%evp-md-ctx-new)))
                   (unwind-protect
                        (with-octets (sig signature)
                          (with-octets (data message)
                            (and (= 1 (%evp-digest-verify-init ctx (cffi:null-pointer) (%evp-sha256)
                                                               (cffi:null-pointer) key))
                                 (= 1 (%evp-digest-verify ctx sig (length signature) data (length message))))))
                     (%evp-md-ctx-free ctx)
                     (%evp-pkey-free key))))))))))

;;; CBOR, as much as WebAuthn uses: integers, byte and text strings, arrays, maps,
;;; booleans and null.

(defun cbor-decode (octets &optional (start 0))
  "The value at START in OCTETS, and where it ends."
  (labels ((byte-at (i) (if (< i (length octets)) (aref octets i) (error "CBOR ends early")))
           (argument (info at)
             (cond ((< info 24) (values info at))
                   ((<= 24 info 27)
                    (let ((n (ash 1 (- info 24))))
                      (values (loop for i below n for v = (byte-at (+ at i)) then (logior (ash v 8) (byte-at (+ at i)))
                                    finally (return v))
                              (+ at n))))
                   (t (error "CBOR: an indefinite length"))))
           (item (at)
             (let* ((initial (byte-at at)) (major (ash initial -5)) (info (logand initial 31)))
               (multiple-value-bind (arg next) (argument info (1+ at))
                 (ecase major
                   (0 (values arg next))
                   (1 (values (- -1 arg) next))
                   (2 (when (> (+ next arg) (length octets)) (error "CBOR ends early"))
                    (values (subseq octets next (+ next arg)) (+ next arg)))
                   (3 (when (> (+ next arg) (length octets)) (error "CBOR ends early"))
                    (values (from-utf8 (subseq octets next (+ next arg))) (+ next arg)))
                   (4 (let ((items '()) (at next))
                        (dotimes (i arg) (multiple-value-bind (v n) (item at) (push v items) (setf at n)))
                        (values (nreverse items) at)))
                   (5 (let ((map (make-hash-table :test 'equal)) (at next))
                        (dotimes (i arg)
                          (multiple-value-bind (k n) (item at)
                            (multiple-value-bind (v n2) (item n)
                              (setf (gethash k map) v at n2))))
                        (values map at)))
                   (7 (values (case info (20 nil) (21 t) (22 :null) (t (error "CBOR: simple ~D" info))) (1+ at))))))))
    (item start)))

;;; What the authenticator and the browser say

(defun parse-auth-data (data)
  "The authenticator's data: rpIdHash, flags, signCount and, when it carries a new
credential, its id and its ES256 key's point."
  (when (< (length data) 37) (error "authenticator data too short"))
  (let* ((flags (aref data 32))
         (parsed (obj "rpIdHash" (subseq data 0 32)
                      "userPresent" (logbitp 0 flags) "userVerified" (logbitp 2 flags)
                      "signCount" (loop for i from 33 below 37 for v = (aref data i) then (logior (ash v 8) (aref data i))
                                        finally (return v)))))
    (when (logbitp 6 flags)
      (let* ((length (logior (ash (aref data 53) 8) (aref data 54)))
             (id (subseq data 55 (+ 55 length)))
             (key (cbor-decode data (+ 55 length))))
        (unless (and (hash-table-p key) (eql 2 (gethash 1 key)) (eql -7 (gethash 3 key)) (eql 1 (gethash -1 key)))
          (error "only ES256 (P-256) passkeys"))
        (setf (gethash "credentialId" parsed) id
              (gethash "x" parsed) (gethash -2 key)
              (gethash "y" parsed) (gethash -3 key))))
    parsed))

(defun client-data-ok-p (client-data type challenge origin)
  "True when the browser's CLIENT-DATA (its JSON, octets) is for ceremony TYPE,
CHALLENGE (octets) and ORIGIN."
  (let ((data (ignore-errors (parse-json (from-utf8 client-data)))))
    (and (hash-table-p data)
         (equal type (jget data "type"))
         (equal origin (jget data "origin"))
         (stringp (jget data "challenge"))
         (constant-time-equal (base64-decode (jget data "challenge")) challenge))))

;;; Challenges: random, single use, five minutes.

(defvar *passkey-challenges* (make-hash-table :test 'equal))
(defvar *passkey-lock* (bt:make-lock "passkeys"))

(defun issue-challenge ()
  (let ((challenge (random-bytes 32)))
    (bt:with-lock-held (*passkey-lock*)
      (let ((now (get-universal-time)))
        (maphash (lambda (k expiry) (when (< expiry now) (remhash k *passkey-challenges*))) *passkey-challenges*)
        (setf (gethash (base64-encode challenge :url t) *passkey-challenges*) (+ now 300))))
    challenge))

(defun take-challenge (client-data)
  "The challenge CLIENT-DATA names, octets, when it was ours and is still good;
it can't be used again."
  (let* ((data (ignore-errors (parse-json (from-utf8 client-data))))
         (key (and (hash-table-p data) (stringp (jget data "challenge"))
                   (base64-encode (base64-decode (jget data "challenge")) :url t))))
    (when key
      (bt:with-lock-held (*passkey-lock*)
        (let ((expiry (gethash key *passkey-challenges*)))
          (remhash key *passkey-challenges*)
          (and expiry (>= expiry (get-universal-time)) (base64-decode key)))))))

(defun rp-id (origin)
  "The RP ID for ORIGIN: its host."
  (let ((host (nth-value 1 (parse-url origin))))
    (or host (bad-request "no host in ~A" origin))))

;;; The passkeys added, in the ConfigMap multigr8-passkeys, signed with the GUI's
;;; secret: their public keys aren't secret, but a key slipped in would let someone
;;; in, so a list that doesn't carry the GUI's own signature counts for nothing.

(defparameter +passkeys-config-map+ "multigr8-passkeys")

(defun passkeys-path () (ns-path (sessions-namespace) "configmaps" +passkeys-config-map+))

(defun read-passkeys ()
  "The passkeys, a list of {id, x, y, signCount, name, created}, or NIL."
  (with-home
    (let ((data (handler-case (jget (kube-request "GET" (passkeys-path)) "data")
                  (kube-error (e) (if (eql 404 (kube-error-status e)) nil (error e))))))
      (when (hash-table-p data)
        (let ((json (jget data "credentials")) (mac (jget data "mac")))
          (if (and (stringp json) (stringp mac) (constant-time-equal (sign json) mac))
              (jlist (obj "list" (parse-json json)) "list")
              (progn (log-warn "passkeys: the stored list isn't signed by this GUI; ignoring it") nil)))))))

(defun write-passkeys (passkeys)
  (with-home
    (let* ((json (to-json (coerce passkeys 'vector)))
           (data (obj "credentials" json "mac" (sign json))))
      (handler-case (kube-merge-patch (passkeys-path) (obj "data" data))
        (kube-error (e)
          (unless (eql 404 (kube-error-status e)) (error e))
          (kube-request "POST" (ns-path (sessions-namespace) "configmaps")
                        :body (obj "apiVersion" "v1" "kind" "ConfigMap"
                                   "metadata" (obj "name" +passkeys-config-map+
                                                   "labels" (obj "app.kubernetes.io/managed-by" "multigr8"))
                                   "data" data)))))))

;;; Adding one (logged in already)

(defun passkey-creation-options (origin)
  (let ((passkeys (read-passkeys)))
    (obj "challenge" (base64-encode (issue-challenge) :url t)
         "rp" (obj "id" (rp-id origin) "name" "multigr8")
         "user" (obj "id" (base64-encode (sha256 "multigr8-operator") :url t) "name" "operator" "displayName" "multigr8 operator")
         "pubKeyCredParams" (arr (obj "type" "public-key" "alg" -7))
         "excludeCredentials" (coerce (mapcar (lambda (p) (obj "type" "public-key" "id" (jget p "id"))) passkeys) 'vector)
         "authenticatorSelection" (obj "residentKey" "preferred" "userVerification" "preferred")
         "attestation" "none"
         "timeout" 300000)))

(defun add-passkey (origin body)
  "Check the browser's new credential (BODY: clientDataJSON, attestationObject,
name) and keep it."
  (let* ((client (base64-decode (or (jget body "clientDataJSON") "")))
         (challenge (or (take-challenge client) (bad-request "that request has expired; try again")))
         (attestation (ignore-errors (cbor-decode (base64-decode (or (jget body "attestationObject") "")))))
         (auth (and (hash-table-p attestation) (ignore-errors (parse-auth-data (gethash "authData" attestation))))))
    (unless (client-data-ok-p client "webauthn.create" challenge origin) (bad-request "the browser's answer isn't for this"))
    (unless auth (bad-request "the authenticator's answer can't be read"))
    (unless (constant-time-equal (jget auth "rpIdHash") (sha256 (rp-id origin))) (bad-request "the passkey is for another site"))
    (unless (jget auth "userPresent") (bad-request "no one was present"))
    (unless (jget auth "credentialId") (bad-request "no credential in the answer"))
    (let* ((id (base64-encode (jget auth "credentialId") :url t))
           (passkey (obj "id" id "x" (base64-encode (jget auth "x") :url t) "y" (base64-encode (jget auth "y") :url t)
                         "signCount" (jget auth "signCount")
                         "name" (truncate-string (let ((n (jget body "name"))) (if (plusp (length (or n ""))) n "passkey")) 60)
                         "created" (iso-time))))
      (write-passkeys (append (remove id (read-passkeys) :key (lambda (p) (jget p "id")) :test #'equal) (list passkey)))
      (log-info "passkey ~A added" (jget passkey "name"))
      (obj "id" id "name" (jget passkey "name")))))

(defun passkeys-json ()
  (coerce (mapcar (lambda (p) (obj "id" (jget p "id") "name" (jget p "name") "created" (jget p "created")))
                  (read-passkeys))
          'vector))

(defun remove-passkey (id)
  (write-passkeys (remove id (read-passkeys) :key (lambda (p) (jget p "id")) :test #'equal))
  (obj "removed" id))

;;; Logging in with one

(defun passkey-request-options (origin)
  (obj "challenge" (base64-encode (issue-challenge) :url t)
       "rpId" (rp-id origin)
       "allowCredentials" (coerce (mapcar (lambda (p) (obj "type" "public-key" "id" (jget p "id"))) (read-passkeys)) 'vector)
       "userVerification" "preferred"
       "timeout" 300000))

(defun passkey-login-p (origin body)
  "True when BODY (id, clientDataJSON, authenticatorData, signature) is a good
assertion by a kept passkey; its counter moves on."
  (let* ((passkeys (read-passkeys))
         (passkey (find (jget body "id") passkeys :key (lambda (p) (jget p "id")) :test #'equal))
         (client (base64-decode (or (jget body "clientDataJSON") "")))
         (challenge (take-challenge client))
         (data (base64-decode (or (jget body "authenticatorData") "")))
         (auth (ignore-errors (parse-auth-data data))))
    (when (and passkey challenge auth
               (client-data-ok-p client "webauthn.get" challenge origin)
               (constant-time-equal (jget auth "rpIdHash") (sha256 (rp-id origin)))
               (jget auth "userPresent")
               (es256-verify (base64-decode (jget passkey "x")) (base64-decode (jget passkey "y"))
                             (concatenate '(vector (unsigned-byte 8)) data (sha256 client))
                             (base64-decode (or (jget body "signature") ""))))
      (let ((stored (or (jget passkey "signCount") 0)) (now (jget auth "signCount")))
        ;; A counter that doesn't move on may mean a cloned key; zero means it has none.
        (when (and (or (plusp stored) (plusp now)) (<= now stored))
          (log-warn "passkey ~A: its counter went from ~D to ~D; refused" (jget passkey "name") stored now)
          (return-from passkey-login-p nil))
        (when (plusp now)
          (setf (gethash "signCount" passkey) now)
          (ignore-errors (write-passkeys passkeys))))
      t)))
