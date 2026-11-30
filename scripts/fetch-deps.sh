#!/bin/sh
# Fetch multigr8's Lisp dependencies into vendor/ from their Git repositories.
# ocicl (ghcr.io) is the usual route; this one needs only github.com.
set -eu
cd "$(dirname "$0")/.."
mkdir -p vendor
while read -r name url; do
  [ -z "$name" ] && continue
  case "$name" in \#*) continue ;; esac
  if [ ! -d "vendor/$name" ]; then
    GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 "$url" "vendor/$name" 2>/dev/null \
      || { echo "fetch-deps: cannot clone $url" >&2; exit 1; }
  fi
done <<'DEPS'
alexandria       https://github.com/scymtym/alexandria.git
babel            https://github.com/cl-babel/babel.git
bordeaux-threads https://github.com/sionescu/bordeaux-threads.git
cffi             https://github.com/cffi/cffi.git
cl-plus-ssl      https://github.com/cl-plus-ssl/cl-plus-ssl.git
flexi-streams    https://github.com/edicl/flexi-streams.git
global-vars      https://github.com/lmj/global-vars.git
split-sequence   https://github.com/sharplispers/split-sequence.git
trivial-features https://github.com/trivial-features/trivial-features.git
trivial-garbage  https://github.com/trivial-garbage/trivial-garbage.git
trivial-gray-streams https://github.com/trivial-gray-streams/trivial-gray-streams.git
usocket          https://github.com/usocket/usocket.git
closer-mop       https://github.com/atgreen/closer-mop.git
shasht           https://github.com/yitzchak/shasht.git
trivial-do       https://github.com/yitzchak/trivial-do.git
fiveam           https://github.com/lispci/fiveam.git
net.didierverna.asdf-flv https://github.com/didierverna/asdf-flv.git
trivial-backtrace https://github.com/hraban/trivial-backtrace.git
DEPS
