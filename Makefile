.PHONY: deps test build toolkit e2e images check-image clean

deps:
	scripts/fetch-deps.sh

test: deps
	scripts/lisp --eval '(require :asdf)' --eval '(asdf:test-system :multigr8)'

build: deps
	scripts/lisp --load scripts/build.lisp

# The development toolkit, for a cluster without the agent image.
# NAMESPACE is the sessions' namespace (MULTIGR8_NAMESPACE).
NAMESPACE ?= multigr8-dev
toolkit:
	scripts/dev-toolkit.sh build/toolkit.txz
	kubectl -n $(NAMESPACE) create configmap multigr8-toolkit --from-file=toolkit.txz=build/toolkit.txz \
	  --dry-run=client -o yaml | kubectl -n $(NAMESPACE) apply --server-side -f -

# Against a GUI started with scripts/dev-serve.sh.
e2e:
	node tests/e2e.mjs

images:
	podman build -t ghcr.io/atgreen/multigr8:latest .
	podman build -t ghcr.io/atgreen/multigr8-agent:latest image

# The session image runs what it promises.
check-image:
	scripts/check-image.sh ghcr.io/atgreen/multigr8-agent:latest

clean:
	rm -rf build
