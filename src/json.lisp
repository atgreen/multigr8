;;;; JSON: hash tables for objects, vectors for arrays, as shasht reads them.

(in-package #:multigr8)

(defun parse-json (text)
  "TEXT (a string or octets) as JSON."
  (let ((shasht:*read-default-null-value* :null))
    (shasht:read-json (if (stringp text) text (from-utf8 text)))))

(defun to-json (value)
  "VALUE as a JSON string. NIL is false; use :null, :empty-array, #() or (obj)."
  (let ((*print-pretty* nil))
    (shasht:write-json value nil)))

(defun obj (&rest keys-and-values)
  "A JSON object of KEYS-AND-VALUES; pairs whose value is :omit are left out."
  (let ((table (make-hash-table :test 'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          unless (eq value :omit)
            do (setf (gethash (if (symbolp key) (string-downcase key) key) table) value))
    table))

(defun arr (&rest values)
  (coerce values 'vector))

(defun jget (value &rest path)
  "Follow PATH (keys, or indices into arrays) into VALUE; NIL where it ends."
  (loop for key in path
        do (setf value
                 (typecase value
                   (hash-table (gethash key value))
                   (vector (and (integerp key) (< -1 key (length value)) (aref value key)))
                   (t nil))))
  (if (eq value :null) nil value))

(defun (setf jget) (new value &rest path)
  "Set the end of PATH in VALUE, making objects on the way."
  (loop for (key . more) on path
        do (if more
               (setf value (or (gethash key value)
                               (setf (gethash key value) (obj))))
               (setf (gethash key value) new)))
  new)

(defun jlist (value &rest path)
  "The array at PATH in VALUE, as a list."
  (coerce (or (apply #'jget value path) #()) 'list))
