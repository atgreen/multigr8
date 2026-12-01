#!/bin/sh
# verify-fencing.sh: check milestone 4 on a gr8s cluster you administer.
#
# Installs multigr8's manifests (all but the GUI's Deployment, which needs the
# published image), runs the GUI from source on this machine with gr8s egress,
# and runs tests/e2e-fenced.mjs against it. Needs cluster-admin in the current
# kubeconfig, sbcl, node and tmux. Leaves the install in place; delete the
# namespaces multigr8 and multigr8-agents to remove it.
#
# VERIFY_PORT (8090) is the test GUI's port. With MULTIGR8_GR8_IMAGE set,
# sessions run under gr8 (Phase 7) and the test checks gr8's controls too;
# MULTIGR8_SIZES and E2E_SIZE pin its sessions to nodes that can mount the image.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
work=$(mktemp -d)
trap 'kill "$gui" 2>/dev/null || true; rm -rf "$work"' EXIT

scripts/fetch-deps.sh
for f in namespaces rbac network-policy quota crd; do
  kubectl apply -f "deploy/$f.yaml"
done
kubectl wait --for=condition=Established crd/agentsessions.multigr8.gr8s.io --timeout=60s

scripts/dev-toolkit.sh "$work/toolkit.txz"
kubectl -n multigr8-agents create configmap multigr8-toolkit \
  --from-file=toolkit.txz="$work/toolkit.txz" --dry-run=client -o yaml | kubectl apply --server-side -f -

# A made-up git token: enough to see the stand-in machinery, not to push.
kubectl -n multigr8 create secret generic multigr8-credentials \
  --from-literal=git-github.com=ghp_verifyfencingnotarealtoken0000000 \
  --dry-run=client -o yaml | kubectl apply -f -

port=${VERIFY_PORT:-8090}
MULTIGR8_NAMESPACE=multigr8-agents MULTIGR8_EGRESS=gr8s MULTIGR8_PORT=$port \
MULTIGR8_CREDENTIALS=multigr8/multigr8-credentials MULTIGR8_DATA="$work/data" \
  scripts/dev-serve.sh > "$work/gui.log" 2>&1 &
gui=$!
for _ in $(seq 60); do curl -fsS "http://127.0.0.1:$port/healthz" >/dev/null 2>&1 && break; sleep 1; done

status=0
node tests/e2e-fenced.mjs "http://127.0.0.1:$port" || status=$?
if [ "$status" -ne 0 ]; then
  echo "--- GUI log"; grep -v '^;' "$work/gui.log" | tail -40
fi
exit "$status"
