# macOS 26 guest on macOS UTM host

> Common setup pattern: see [Guest image setup](../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Boots a macOS **26** guest via the Apple Virtualization framework. The
restore image is an `.ipsw` rather than an ISO; the disk has no
autoinstall seed (macOS has no cloud-init equivalent) so first boot
lands at Setup Assistant.

**Host requirements** (verified by `New-GuestVM.ps1`):

* macOS **15** Sequoia or later (host).
* Apple Silicon **M4** or later. M1/M2/M3 are explicitly rejected.
* UTM **v4.6** or later (Apple backend, `ConfigurationVersion 4`).
* Command Line Tools for Xcode -- `swift` is on PATH; the embedded VZ
  helpers in `Initialize-GuestImage.ps1` / `New-GuestVM.ps1` need it.

Cross-host concepts: [Hosts -- ...](../../README.md).

## One-time

From `yuruna/host/macos.utm/guest.macos.26` (do not `sudo`):

```
pwsh ./Initialize-GuestImage.ps1
```

Apple does not publish a stable IPSW URL, so the script asks
`VZMacOSRestoreImage.fetchLatestSupported` (Apple Virtualization framework)
for the latest macOS 26 build for this host's hardware bucket and
downloads it (~15-20 GB) into `~/.yuruna/image/macos.env/`. The
image reuse check avoids re-downloading the same build.

## For each VM

```
pwsh ./New-GuestVM.ps1                       # default macos-26-01
pwsh ./New-GuestVM.ps1 -VMName myhost
pwsh ./New-GuestVM.ps1 -CpuCount 6 -MemoryMiB 12288 -DiskSizeGiB 256
```

`New-GuestVM.ps1` drives `VZMacOSInstaller.install` from an embedded Swift
helper: it picks the most-featureful supported configuration for this
host, allocates `Data/aux.img` and a sparse `Data/disk.img`, restores
the IPSW (~15-25 min on M4 Pro), and writes the resulting
`hardwareModel` / `machineIdentifier` base64 blobs into the UTM
`config.plist` (`System.MacPlatform.{hardwareModel,machineIdentifier}`).

After the script returns, double-click the `.utm` bundle in Finder to
import it into UTM and start the VM.

## Test harness integration (TBD)

The Setup Assistant flow is not automated yet. Until OCR templates and
a `test/sequences/start.guest.macos.26.yml` sequence land, the harness
can create the bundle and start the VM (`Wait-VMRunning` succeeds
because the VM process exists), but every interactive step after that
must be driven by hand. Treat this guest as "scaffolding-ready,
sequence-pending".

That sequence will follow the same contract as
`start.guest.ubuntu.server.24.yml` -- the GUI steps that walk Setup
Assistant to a logged-in desktop and rotate the operator-chosen
initial password.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

Back to [Yuruna](../../../README.md)
