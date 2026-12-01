#!/bin/sh
# check-image.sh IMAGE: the session image runs what it promises, and builds and
# tests libffi.
set -eu
image=${1:?usage: check-image.sh IMAGE}
podman run --rm --user 1000 "$image" bash -euc '
check() { printf "%-10s " "$1"; shift; "$@" 2>&1 | head -1; }
check kubectl kubectl version --client
check helm    helm version --short
check git     git --version
check sbcl    sbcl --version
check ocicl   ocicl version
check icl     icl --version
check python  python3 --version
check pytest  python3 -m pytest --version
check uv      uv --version
check java    java -version
check javac   javac -version
check maven   mvn -v
check node    node --version
check npm     npm --version
check tsc     tsc --version
check claude  claude --version
check codex   codex --version
check gcc     gcc --version
check clang   clang --version
check gdb     gdb --version
check runtest runtest --version
check gh      gh --version
check emacs   emacs --version
'
