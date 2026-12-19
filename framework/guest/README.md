# Guests -- workloads that run inside a VM

Each subfolder holds the workload scripts (Code, k8s, n8n, postgresql,
...) that run **inside** a running guest, independent of which host
created the VM.

- [Amazon Linux 2023](amazon.linux.2023/README.md)
- [macOS 26](macos.26/README.md) -- Apple Silicon only; Setup Assistant not yet automated
- [Ubuntu Server 24.04](ubuntu.server.24/README.md)
- [Ubuntu Server 26.04](ubuntu.server.26/README.md)
- [Windows 11](windows.11/README.md)

Project-wide architecture: [Yuruna Architecture](../../docs/architecture.md). VM provisioning
scripts (per hypervisor): [Hosts -- ...](../host/README.md).

## Guest workload pattern

Workloads are installed by fetching and running one script each. The
fetcher honors `YurunaCacheContent`:

```
# Linux guests (E_SHA: the script's SHA-256, see below)
E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/<name>/<name>.<workload>.sh
```

```
# Windows 11 guest (elevated), first run
$nc = if ($env:YurunaCacheContent) { "?nocache=$env:YurunaCacheContent" } else { "" }
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/framework/guest/windows.11/Update-WindowsGuest.ps1$nc" | iex
```

After the update, open a new elevated console and use the script name for the
[Windows workload](windows.11/README.md#available-workloads) you want to install.

Ubuntu 24 and 26 use the same scripts for update, code, Kubernetes, n8n, openclaw and
PostgreSQL in `framework/guest/shared/`. Each release has an entrypoint that verifies the
specified SHA-256 before it runs a local script. As an alternative, the entrypoint gives
the installed fetcher that digest. The fetcher keeps the script arguments. The shared
scripts keep their alternatives for the retry library.

If a shared script or version changes, `framework/tools/sync_release_wrappers.py` reads
`VERSION` and generates the entrypoints again. The pre-commit hook runs this tool and
stages all 12 entrypoints. Outside the hook, run the tool directly. Use `--check` to find
obsolete wrappers.

For the browser workload on each release, the fetcher uses the path
`framework/guest/shared/ubuntu.browser.sh`. This workload has no entrypoint.

Available workloads are listed in each guest folder's `README.md` (linked
above) and documented per-workload under [../../docs/](../../docs/) -- see [Guest
workloads](../../docs/guest-image-setup.md#guest-workloads) for
code/n8n/openclaw/postgresql, and [kubernetes.md](../../docs/kubernetes.md).

### Supplying the digest by hand

The Linux fetcher hands whatever it downloads straight to `bash`. The download
comes from the host service over plain HTTP, or from GitHub when the
host is unreachable, so the bytes alone prove nothing: the fetcher refuses to
run a script unless it is also given that script's expected SHA-256 through a
channel other than the download. Cycles supply the digest themselves; a
hand run passes it as `E_SHA`, taken from a checkout you trust and not from the
guest. When no digest can be obtained (manual recovery), prefix
`EXEC_ALLOW_UNVERIFIED=1` instead: the script then runs unchecked, under a
warning banner that names the file. The override never excuses a wrong digest,
and it is ignored when the harness sets `EXEC_REQUIRE_SHA256=1`.

```
# On a machine you trust, in a checkout of the commit you reviewed:
sha256sum framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh   # macOS: shasum -a 256 <file>
(Get-FileHash framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh).Hash   # PowerShell

# In the guest, with the digest printed above (upper or lower case):
E_SHA=<digest> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.code.sh

# Under sudo, the assignment goes after "sudo" (sudo clears the environment otherwise):
sudo E_SHA=<digest> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh

# Last resort, no digest obtainable:
EXEC_ALLOW_UNVERIFIED=1 /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/ubuntu.server.24/ubuntu.server.24.update.sh
```

- Hash the file the guest will actually fetch: your working tree while the host
  host service is serving it, or the commit named by `E_FB_REF` when the
  guest falls back to GitHub (`git show <commit>:<path> | sha256sum`). Pin that
  fallback with `E_FB_REPO=<owner>/<repo> E_FB_REF=<full commit hash>`; without
  them the guest uses the commit baked into `/etc/yuruna/host.env`.
- `E_RETRY_SHA` is needed only on a guest that lacks
  `/usr/local/lib/yuruna/yuruna-retry.sh`, which every Yuruna-provisioned guest
  has. Without it that library is not installed.
- For an Ubuntu entrypoint in `framework/guest/ubuntu.server.*/`, supply only the digest
  of the entrypoint file. The entrypoint supplies the specified digest of the shared
  workflow that it runs.
- An update script needs no digest when it is piped over SSH from your checkout
  instead (the ad hoc recipe in
  [guest-image-setup.md](../../docs/guest-image-setup.md)): the bytes never take the
  fetch path. An Ubuntu entrypoint piped that way still fetches its shared
  workflow, under its own pinned digest.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../README.md)
