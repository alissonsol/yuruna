# Ubuntu Server 24.04 guest on macOS UTM host

> Common setup pattern: see [Guest image setup](../../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Boots the Ubuntu **Server** 24.04 live ISO for autoinstall. The Server
ISO ships `linux-generic` on the cdrom plus a network-configured
`/etc/apt/sources.list.d/ubuntu.sources`, so curtin's `install_kernel`
step always succeeds. The install ends by powering the VM off; the
next start boots the installed system to a text-mode login.

**Nested-virt requirements (Docker/KVM inside the VM)**: macOS 15+,
Apple **M3+**, UTM v4.6+. `New-GuestVM.ps1` validates only baseline
compatibility (macOS 12+, any M-series, UTM 4.0+); the nested-virt
floor is not checked -- verify it separately before use.
Cross-host concepts: [Hosts -- ...](../../README.md).

## One-time

From `yuruna/framework/host/macos.utm/guest.ubuntu.server.24` (do not `sudo`):

```
pwsh ./Initialize-GuestImage.ps1
```

## For each VM

```
pwsh ./New-GuestVM.ps1                   # default ubuntu-server01
pwsh ./New-GuestVM.ps1 -VMName myhost
```

Double-click `HOSTNAME.utm` in `~/.yuruna/guest.nosync/` to import and
start. Autoinstall is fully unattended. When the VM stops at the end of
the install, start it again; see
[Ubuntu installs end with a power-off and a cold start](../../../../docs/host-macos.md#42885ada-0014).
Keep the cache VM running for much faster
rebuilds.

The [start sequence](../../../runner/sequences/start.guest.ubuntu.server.24.macos.utm.yml)
specifies the default user `yuuser24`. To use a different name, specify `-Username`.

The [authentication extension](../../../runner/extension/authentication/)
supplies the initial password from the vault for this cycle.
The password **expires** at the first login.
The test sequence supplies the current password, the new password and
the new password again when the operating system asks for them.
See [the vault model](../../../../operate/read.more.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
