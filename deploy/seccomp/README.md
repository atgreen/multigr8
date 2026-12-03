# The builder's seccomp profile

`builder.json` is what multigr8-build's builder Pods run under
(`localhostProfile: multigr8/builder.json`): Docker's default profile, as an OCI
profile for x86-64, with the calls buildah needs to make its own user namespace
and mounts in a Pod's user namespace (unshare, clone, setns, mount and the new
mount API, pivot_root, chroot). Everything else Docker's default refuses still
fails, keyctl, bpf and kexec_load among them.

Put it on every node that may run a session:

    sudo install -D -m 0644 builder.json /var/lib/kubelet/seccomp/multigr8/builder.json

A node without it can't start a builder; sessions don't need it.

To make it again from Docker's profile:

    curl -fsSLO https://raw.githubusercontent.com/moby/profiles/main/seccomp/default.json
    python3 make-builder-profile.py default.json builder.json
