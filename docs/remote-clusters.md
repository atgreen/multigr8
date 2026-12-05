# Sessions on a remote cluster, with only outbound connections

This page shows how to run some sessions on a cluster outside the homelab, a
cloud VM say, so that nothing there ever connects back in. It adds to *More
than one cluster* in the README, which covers the `MULTIGR8_CLUSTERS` file.

## What crosses the network

The GUI is the only thing that connects, and it connects only to the remote
cluster's API:

| What | How |
|---|---|
| Sessions, their Pods, flows | the GUI's watches, through the API |
| Terminals, reviews, logs | exec and log streams, through the API |
| Hook events (working, needs you, finished) | each session appends them to `~/.multigr8/events`; the GUI follows the file with `tail -F` through exec |
| S3 keys | the GUI mints each one and writes it into the Pod through exec |
| Builds (`multigr8-build`) | asked in the event file; the answer, log and outcome are written back through exec |
| Images | pulled from a registry the cluster can reach (`make push-images REGISTRY=...`), not the homelab's |

A remote cluster gets no hook URL, and never inherits the homelab's S3 service
or registry.

## The tunnel

Keep the remote API off the internet. On the VM, let the firewall (or the cloud
provider's security group) admit SSH only. On a homelab machine, run the tunnel
as a service:

```ini
# /etc/systemd/system/multigr8-cloud-tunnel.service
[Unit]
Description=Tunnel to the cloud cluster's API
After=network-online.target
Wants=network-online.target

[Service]
User=multigr8
ExecStart=/usr/bin/ssh -N -i /etc/multigr8/cloud-tunnel.key \
  -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
  -o ForwardAgent=no -o StrictHostKeyChecking=yes \
  -L 127.0.0.1:16443:127.0.0.1:6443 tunnel@cloud-vm.example.net
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

- Use a key made for this alone. On the VM, restrict it in `~tunnel/.ssh/authorized_keys`:
  `restrict,port-forwarding,permitopen="127.0.0.1:6443",command="/bin/false" ssh-ed25519 AAAA...`
  It can then forward to the API and do nothing else: no shell, no agent, no
  other port.
- Use `-L` only, never `-R`. A reverse forward starts from the homelab, but it
  opens a way from the cloud back in, which is what this setup avoids.
- Run the GUI on the machine that holds the tunnel, or forward to it, since the
  tunnel listens on loopback.

The GUI's kubeconfig for the cloud then points at the tunnel:

```yaml
clusters:
- name: cloud
  cluster:
    server: https://127.0.0.1:16443
    certificate-authority-data: ...   # the cloud cluster's CA
```

The gr8s API certificate already lists `127.0.0.1` and `localhost`, so no
`tls-server-name` is needed. A Kubernetes whose certificate doesn't list them
needs `tls-server-name` set to a name it does list.

## What the GUI may do there

Give the GUI's identity on the remote cluster the rights `deploy/rbac.yaml` gives
it at home, not cluster-admin: the sessions' namespace, project namespaces
(`mg8-*`), and reading nodes for capacity. Without node access the queue
doesn't limit sessions by capacity on that cluster. It still runs.

## If the remote cluster is compromised

What it **can** do:

- Show you anything about its own sessions: their states, screens, lines,
  flows and names. The GUI treats all of it as untrusted. Pages escape it,
  event lines are parsed strictly and dropped when malformed (counted on the
  health page), and builds and keys are only ever written back to the session
  that asked.
- Read what its sessions are given. That includes the real tokens gr8s puts
  on their requests at its egress proxy (GitHub, the Claude subscription
  token). gr8s needs them in the cluster to do that. Their stand-ins are all a
  session sees, but whoever owns the cluster sees the Secrets. Give cloud
  sessions only tokens you are prepared to rotate.
- Read its own sessions' S3 keys. These are narrowed to their project's bucket
  and last at most `s3KeySeconds`.
- Keep or fake its sessions' work.

What it **can't** do:

- Connect to the homelab. Nothing there is told where the GUI is.
- Take over a session of the GUI's own cluster, or one another cluster
  reported first, by naming one of its claims the same.
- Get an agent's login from home. Logins are never copied: each cluster logs
  in for itself.
- Get the keys the GUI holds for it: the S3 admin key `s3-admin-NAME` and the
  ECR key `ecr-NAME` stay in the GUI, and the cluster only receives what they
  mint.
- Read the homelab's credentials Secret, or any token its own sessions don't
  use.

If you suspect it, remove its entry from `MULTIGR8_CLUSTERS`, restart the GUI,
and rotate the tokens its sessions used.
