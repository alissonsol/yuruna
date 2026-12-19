# Amazon Linux 2023 Guest - Workloads

See [Guests -- ...](../README.md) for the guest workload pattern.

Create the guest first:
[macOS UTM](../../host/macos.utm/guest.amazon.linux.2023/README.md) -
[Windows Hyper-V](../../host/windows.hyper-v/guest.amazon.linux.2023/README.md) -
[Ubuntu KVM](../../host/ubuntu.kvm/guest.amazon.linux.2023/README.md).

## Post-install setup

In a guest terminal:

```
E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.<workload>.sh
```

Set `E_SHA` to the SHA-256 that the fetcher must use for this script. See
[Supplying the digest by hand](../README.md#supplying-the-digest-by-hand).

Run `amazon.linux.2023.update.sh` first.

### Available workloads

| `<workload>` | Description |
|--------------|-------------|
| `update` | System update |
| `code` | [Code](../../../docs/guest-image-setup.md#code): Java JDK, .NET SDK, Git, VS Code |
| `n8n` | [n8n](../../../docs/guest-image-setup.md#n8n) workflow automation |
| `openclaw` | [OpenClaw](../../../docs/guest-image-setup.md#openclaw): Git, Node.js, OpenClaw AI agent |
| `postgresql` | [PostgreSQL](../../../docs/guest-image-setup.md#postgresql) from the AL2023 repos |

The Kubernetes workload (`k8s`) is intentionally out of scope for
Amazon Linux 2023; use an Ubuntu Server guest instead.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
