#!/bin/sh
# Run the GUI from source against the current kubeconfig's namespace, on the
# loopback, without a login and without gr8s egress: for development only.
# Needs the development toolkit ConfigMap (scripts/dev-toolkit.sh).
root=$(cd "$(dirname "$0")/.." && pwd)
export MULTIGR8_NO_LOGIN=${MULTIGR8_NO_LOGIN-1}
export MULTIGR8_ADDRESS=${MULTIGR8_ADDRESS:-127.0.0.1}
export MULTIGR8_PORT=${MULTIGR8_PORT:-8080}
export MULTIGR8_EGRESS=${MULTIGR8_EGRESS:-none}
export MULTIGR8_TOOLKIT=${MULTIGR8_TOOLKIT-multigr8-toolkit}
export MULTIGR8_DATA=${MULTIGR8_DATA:-$root/.dev-data}
export MULTIGR8_STORAGE=${MULTIGR8_STORAGE:-2Gi}
export MULTIGR8_CPU_REQUEST=${MULTIGR8_CPU_REQUEST:-250m}
export MULTIGR8_MEMORY_REQUEST=${MULTIGR8_MEMORY_REQUEST:-256Mi}
export MULTIGR8_CPU_LIMIT=${MULTIGR8_CPU_LIMIT:-1}
export MULTIGR8_MEMORY_LIMIT=${MULTIGR8_MEMORY_LIMIT:-1Gi}
# A larger class for heavy work, chosen per session or mission: its limits are a
# cap, not a reservation, so it still schedules on a laptop.
export MULTIGR8_SIZES=${MULTIGR8_SIZES:-'{"large": {"cpu": "4", "memory": "6Gi", "cpuRequest": "500m", "memoryRequest": "512Mi"}}'}
exec "$root/scripts/lisp" --eval '(require :asdf)' --eval '(asdf:load-system :multigr8)' \
  --eval '(multigr8:main)'
