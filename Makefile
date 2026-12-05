.PHONY: deps test build toolkit e2e images push-images check-image clean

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

# REGISTRY is where the images go: a cluster's own registry, or its cloud
# provider's (ECR, Artifact Registry, ACR) for a cluster that can't reach this one's.
REGISTRY ?= ghcr.io/atgreen
images:
	podman build -t $(REGISTRY)/multigr8:latest .
	podman build -t $(REGISTRY)/multigr8-agent:latest image

push-images: images
	podman push $(REGISTRY)/multigr8:latest
	podman push $(REGISTRY)/multigr8-agent:latest

# The session image runs what it promises.
check-image:
	scripts/check-image.sh $(REGISTRY)/multigr8-agent:latest

clean:
	rm -rf build
