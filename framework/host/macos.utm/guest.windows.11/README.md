# Windows 11 guest on macOS UTM host

> Common setup pattern: see [Guest image setup](../../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Minimal commands. Walkthrough: [Windows 11 guest on macOS UTM host -- Nerd-Level Details](read.more.md). Cross-host
concepts: [Hosts -- ...](../../README.md).

**Requirements**: macOS 12+, Apple Silicon (M1+), UTM v4.0+ -- verified
by `New-GuestVM.ps1`.

## One-time

From `yuruna/framework/host/macos.utm/guest.windows.11` (do not `sudo`):

```
pwsh ./Initialize-GuestImage.ps1
```

Downloads the Windows 11 ARM64 ISO and UTM Guest Tools (SPICE + VirtIO)
into `~/.yuruna/image/windows.env/`. Prints manual instructions for ISOs it
can't fetch -- see [Windows 11 guest on macOS UTM host -- Nerd-Level Details](read.more.md).

## For each VM

```
pwsh ./New-GuestVM.ps1                   # default hostname
pwsh ./New-GuestVM.ps1 -VMName myhost
```

The script imports `HOSTNAME.utm` into UTM, starts the VM, and sends the
initial DVD boot key through its local VNC connection. The installer runs
unattended (~15 min); the UTM window does not need keyboard focus.

After install:

1. Stop the VM. In UTM -> Drives, remove `HOSTNAME.iso` and `seed.iso`.
2. Add a USB CD drive for
   `~/.yuruna/image/windows.env/host.macos.utm.guest.windows.11.spice.iso`.
3. Start, open File Explorer -> CD, run **UTM Guest Tools** (SPICE +
   VirtIO network -- no network before now).
4. After reboot: stop, remove the `spice.iso` drive, start.

> SPICE ISO must **not** be attached during the initial install -- its
> own `autounattend.xml` interrupts unattended setup.

## Update

Auto-logon to `ywuser1` / `password` on first boot (change forced next
login). Elevated PowerShell:

```
$nc = if ($env:YurunaCacheContent) { "?nocache=$env:YurunaCacheContent" } else { "" }
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/framework/guest/windows.11/Update-WindowsGuest.ps1$nc" | iex
Restart-Computer
```

`$env:YurunaCacheContent`: see
[Caching](../../../../docs/caching.md).

## Next

[Windows 11 workloads](../../../guest/windows.11/README.md)

Read more: [Windows 11 guest on macOS UTM host -- Nerd-Level Details](read.more.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
