;;;; The multigr8 package.

(defpackage #:multigr8
  (:use #:cl)
  (:import-from #:alexandria
                #:when-let #:if-let #:ensure-list #:read-file-into-string
                #:read-file-into-byte-vector #:hash-table-keys)
  (:export #:main #:start #:stop #:*config*))
