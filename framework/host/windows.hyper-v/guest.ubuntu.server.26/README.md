# Ubuntu Server 26.04 guest on Windows Hyper-V host

> Common setup pattern: see [Guest image setup](../../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Boots the Ubuntu **Server** 26.04 live ISO for autoinstall. The Server
ISO ships `linux-generic` on the cdrom plus a network-configured
`/etc/apt/sources.list.d/ubuntu.sources`, so curtin's `install_kernel`
step always succeeds. First boot lands in a text-mode login.

Cross-host concepts: [Hosts -- ...](../../README.md).

## One-time

From `yuruna\framework\host\windows.hyper-v\guest.ubuntu.server.26` in
elevated PowerShell:

```
.\Initialize-GuestImage.ps1
```

## For each VM

```
.\New-GuestVM.ps1                       # default ubuntu-server01
.\New-GuestVM.ps1 -VMName myhost
```

Start from Hyper-V Manager. Autoinstall is fully unattended
(`interactive-sections: []`). Keep the cache VM running
for much faster rebuilds.

The [start sequence](../../../runner/sequences/start.guest.ubuntu.server.26.yml)
specifies the default user `yuuser26`. To use a different name, specify `-Username`.

The [authentication extension](../../../runner/extension/authentication/)
supplies the initial password from the vault for this cycle.
The password **expires** at the first login.
The test sequence supplies the current password, the new password and
the new password again when the operating system asks for them.
See [the vault model](../../../../operate/read.more.md).

Remove the DVD drives so that the VM starts from disk at the next boot.

```
Get-VMDvdDrive -VMName 'ubuntu-server01' | Remove-VMDvdDrive
```

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
