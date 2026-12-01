;;;; Build build/multigr8, one executable: scripts/lisp --load scripts/build.lisp
(require :asdf)
(asdf:load-system :multigr8)
(ensure-directories-exist "build/")
(sb-ext:save-lisp-and-die "build/multigr8"
                          :executable t
                          :toplevel (lambda () (multigr8:main) (uiop:quit 0))
                          :save-runtime-options nil
                          :compression nil)
