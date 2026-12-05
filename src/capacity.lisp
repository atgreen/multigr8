;;;; Capacity (docs/prd.md, Phase 9; multigr8-666.3): the cluster's nodes, what is
;;;; free on each, and the sessions on them. The queue starts a session only where
;;;; its requests fit a Ready node its size may use. Nodes are read every few
;;;; seconds at most; a GUI that may not read them doesn't hold the queue back.

(in-package #:multigr8)

(defun parse-quantity (string)
  "A Kubernetes quantity (500m, 2, 1Gi, 2G) as a rational number of base units;
NIL when it isn't one."
  (let* ((string (string-trim " " (or string "")))
         (suffixes '(("Ki" . 1024) ("Mi" . 1048576) ("Gi" . 1073741824) ("Ti" . 1099511627776)
                     ("m" . 1/1000) ("k" . 1000) ("M" . 1000000) ("G" . 1000000000) ("T" . 1000000000000)))
         (suffix (find-if (lambda (s) (and (> (length string) (length (car s)))
                                           (string= (car s) string :start2 (- (length string) (length (car s))))))
                          suffixes))
         (digits (if suffix (subseq string 0 (- (length string) (length (car suffix)))) string)))
    (when (and (plusp (length digits)) (every (lambda (c) (or (digit-char-p c) (char= c #\.))) digits)
               (<= (count #\. digits) 1) (digit-char-p (char digits 0)))
      (let* ((dot (position #\. digits))
             (number (if dot
                         (+ (parse-integer digits :end dot)
                            (if (< (1+ dot) (length digits))
                                (/ (parse-integer digits :start (1+ dot)) (expt 10 (- (length digits) dot 1)))
                                0))
                         (parse-integer digits))))
        (* number (if suffix (cdr suffix) 1))))))

(defun node-ready-p (node)
  (some (lambda (c) (and (equal (jget c "type") "Ready") (equal (jget c "status") "True")))
        (jlist node "status" "conditions")))

(defun pod-requests (pod)
  "POD's CPU and memory requests, summed over its containers."
  (loop for container in (jlist pod "spec" "containers")
        sum (or (parse-quantity (jget container "resources" "requests" "cpu")) 0) into cpu
        sum (or (parse-quantity (jget container "resources" "requests" "memory")) 0) into memory
        finally (return (values cpu memory))))

(defun node-capacity (nodes pods)
  "Each of NODES as {name, ready, cpu, memory, freeCpu, freeMemory, labels,
sessions}: what it may hold less what PODS still running on it request. A node
that says nothing of its resources has cpu NIL, and fits nothing."
  (loop for node in nodes
        for name = (object-name node)
        for cpu = (parse-quantity (jget node "status" "allocatable" "cpu"))
        for memory = (parse-quantity (jget node "status" "allocatable" "memory"))
        for here = (remove-if-not (lambda (pod) (and (equal name (jget pod "spec" "nodeName"))
                                                     (not (member (jget pod "status" "phase") '("Succeeded" "Failed")
                                                                  :test #'equal))))
                                  pods)
        collect (multiple-value-bind (used-cpu used-memory)
                    (loop for pod in here
                          for (c m) = (multiple-value-list (pod-requests pod))
                          sum c into cs sum m into ms finally (return (values cs ms)))
                  (obj "name" name "ready" (node-ready-p node)
                       "cpu" (or cpu :null) "memory" (or memory :null)
                       "freeCpu" (if cpu (- cpu used-cpu) :null) "freeMemory" (if memory (- memory used-memory) :null)
                       "labels" (or (jget node "metadata" "labels") (obj))
                       "sessions" (coerce (loop for pod in here
                                                for session = (label pod +label-session+)
                                                when session collect session)
                                          'vector)))))

(defun fit-node (capacity cpu memory selector)
  "The Ready node in CAPACITY whose labels match SELECTOR with room for CPU and
MEMORY, the one with least CPU to spare; NIL when none has room."
  (let ((fits (remove-if-not
               (lambda (node)
                 (and (jget node "ready") (realp (jget node "freeCpu")) (realp (jget node "freeMemory"))
                      (>= (jget node "freeCpu") cpu) (>= (jget node "freeMemory") memory)
                      (or (null selector)
                          (loop for key being the hash-keys of selector using (hash-value value)
                                always (equal value (jget node "labels" key))))))
               capacity)))
    (and fits (jget (first (sort (copy-list fits) #'< :key (lambda (n) (jget n "freeCpu")))) "name"))))

;;; What the GUI last read

(defvar *capacities* (make-hash-table :test 'equal)
  "Each cluster's NODE-CAPACITY when last read, or :UNKNOWN when its nodes can't be
read, and when: (capacity . time), by cluster name (multigr8-j31.2).")
(defvar *capacity-lock* (bt:make-lock "capacity"))

(defun read-capacity ()
  "The cluster's capacity now; :UNKNOWN when its nodes can't be read. Without leave
to list every Pod, only the sessions' own count against the nodes."
  (handler-case
      (let ((nodes (jlist (kube-request "GET" "/api/v1/nodes") "items"))
            (pods (handler-case (jlist (kube-request "GET" "/api/v1/pods") "items")
                    (kube-error ()
                      (with-state (loop for record being the hash-values of *sessions*
                                        when (and (session-pod record) (session-here-p record))
                                          collect (session-pod record)))))))
        (node-capacity nodes pods))
    (kube-error (e)
      (unless (eq (car (gethash (current-cluster-name) *capacities*)) :unknown)
        (log-info "capacity~@[ on ~A~] unknown, so not limiting the queue: ~A"
                  (current-cluster-name) (kube-error-message e)))
      :unknown)))

(defun current-capacity (&key (max-age 5))
  "The capacity of the cluster bound now, read again when older than MAX-AGE seconds."
  (bt:with-lock-held (*capacity-lock*)
    (let ((cached (gethash (current-cluster-name) *capacities*)))
      ;; Seconds are coarse: a MAX-AGE of 0 always reads again.
      (if (or (null cached) (zerop max-age) (> (- (get-universal-time) (cdr cached)) max-age))
          (car (setf (gethash (current-cluster-name) *capacities*)
                     (cons (read-capacity) (get-universal-time))))
          (car cached)))))

(defun spec-requests (spec)
  "What a session of SPEC requests: (values cpu memory node-selector)."
  (let ((size (find-size (jget spec "size"))))
    (values (parse-quantity (or (and size (size-cpu-request size)) (config-cpu-request *config*)))
            (parse-quantity (or (and size (size-memory-request size)) (config-memory-request *config*)))
            (and size (size-node-selector size)))))

(defun take-room (spec)
  "True when a session of SPEC fits a node now, which is then counted as holding
it until capacity is read again; true too when capacity is unknown."
  (let ((capacity (current-capacity)))
    (or (eq capacity :unknown)
        (multiple-value-bind (cpu memory selector) (spec-requests spec)
          (let ((node (fit-node capacity (or cpu 0) (or memory 0) selector)))
            (when node
              (bt:with-lock-held (*capacity-lock*)
                (let ((entry (find node (if (listp capacity) capacity '())
                                   :key (lambda (n) (jget n "name")) :test #'equal)))
                  (when entry
                    (decf (gethash "freeCpu" entry) (or cpu 0))
                    (decf (gethash "freeMemory" entry) (or memory 0)))))
              t))))))

(defun capacity-json ()
  "The capacity page's figures, read afresh: it is opened by hand."
  (let ((capacity (current-capacity :max-age 0)))
    (if (eq capacity :unknown)
        (obj "known" nil "nodes" #())
        (obj "known" t
             "nodes" (coerce (loop for node in capacity
                                   collect (let ((copy (alexandria:copy-hash-table node)))
                                             (dolist (key '("cpu" "freeCpu" "memory" "freeMemory") copy)
                                               (let ((v (gethash key copy)))
                                                 (when (rationalp v) (setf (gethash key copy) (float v 1d0)))))))
                             'vector)))))
