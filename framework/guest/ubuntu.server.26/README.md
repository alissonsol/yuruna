# Ubuntu Server 26.04 Guest - Workloads

See [Guests -- ...](../README.md) for the guest workload pattern.

Create the guest first:
[macOS UTM](../../host/macos.utm/guest.ubuntu.server.26/README.md) -
[Windows Hyper-V](../../host/windows.hyper-v/guest.ubuntu.server.26/README.md) -
[Ubuntu KVM](../../host/ubuntu.kvm/guest.ubuntu.server.26/README.md).

## Post-install setup

In a guest terminal:

```
E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.26/ubuntu.server.26.<workload>.sh
```

Set `E_SHA` to the SHA-256 that the fetcher must use for this script. See
[Supplying the digest by hand](../README.md#supplying-the-digest-by-hand).

Run `ubuntu.server.26.update.sh` first.

### Available workloads

| `<workload>` | Description |
|--------------|-------------|
| `update` | System update |
| `code` | [Code](../../../docs/guest-image-setup.md#code): Java JDK, .NET SDK, Git, VS Code |
| `n8n` | [n8n](../../../docs/guest-image-setup.md#n8n) workflow automation |
| `openclaw` | [OpenClaw](../../../docs/guest-image-setup.md#openclaw): Git, Node.js, OpenClaw AI agent |
| `postgresql` | [PostgreSQL](../../../docs/guest-image-setup.md#postgresql) from PGDG |
| `k8s` | [k8s](../../../docs/kubernetes.md#guest-side-prerequisites): Docker, Kubernetes, PowerShell, Helm, OpenTofu, mkcert |
| `stash-service` | [stash service](../../../docs/stash-guide.md): Yuruna distributed storage backend |
| `download-agent-service` | [download agent](../../../docs/download-agent.md): one download for the whole lab |
| `pool-control-service` | [pool control service](../../../docs/pool-admin.md) for assigning hosts to pools |

The [browser](../../../docs/guest-image-setup.md#browser) for page steps has no entrypoint
in this folder. Run the shared script with its path.

```
E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/shared/ubuntu.browser.sh
```

Cloud CLIs and Graphviz are optional and are not installed by the Ubuntu
`k8s` workload. Keep them in a separate opt-in installation when needed.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
