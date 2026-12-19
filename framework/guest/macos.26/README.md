# macOS 26 Guest - Workloads

See [Guests -- ...](../README.md) for the guest workload pattern.

Create the guest first:
[macOS UTM](../../host/macos.utm/guest.macos.26/README.md).

Generic, host-agnostic scripts for a macOS 26 guest. Only
[host.macos.utm](../../host/macos.utm/guest.macos.26/) ships an
implementation so far -- macOS guests on Apple Silicon require the Apple
Virtualization framework, so Hyper-V (Windows) and KVM (Linux) hosts
cannot run them.

Hardware floor (enforced by `framework/host/macos.utm/guest.macos.26/New-GuestVM.ps1`):

* Host macOS 15 Sequoia or later (Virtualization.framework macOS-guest
  surface keeps moving -- pinning to 15 keeps this script aligned with
  the same `VZMacOSRestoreImage` / `VZMacOSInstaller` API the other
  guests' host scripts already depend on).
* Apple Silicon **M4** or later. macOS guests technically run on M1+,
  but Yuruna pins this guest to M4+. The other macOS UTM guests accept
  any Apple M chip: they run on the QEMU+HVF backend, which does not
  expose nested virtualization, so no chip floor applies to them.
* UTM 4.6 or later (Apple backend, `ConfigurationVersion 4`).

## Setup Assistant is not automated yet

macOS has no cloud-init/autoinstall equivalent. After
`New-GuestVM.ps1` restores the IPSW the first boot lands in Setup
Assistant (region, keyboard, Wi-Fi, Apple ID, etc.). Driving that
flow from the test harness needs OCR templates and a sequence under
`framework/runner/sequences/start.guest.macos.26.yml` -- neither exists yet.

The supported workflow is:

1. `pwsh framework/host/macos.utm/guest.macos.26/Initialize-GuestImage.ps1` (downloads the
   latest macOS 26 IPSW once).
2. `pwsh framework/host/macos.utm/guest.macos.26/New-GuestVM.ps1` (creates a UTM
   bundle and restores the IPSW into it -- ~15-25 min).
3. Open `~/.yuruna/guest.nosync/<VMName>.utm` in UTM, walk through
   Setup Assistant manually.

`macos.26.update.sh` runs `softwareupdate -i -a`, for the eventual
workload step that runs *after* an operator-provisioned guest is online;
it is not invoked by `New-GuestVM.ps1`.

### Available workloads

| `<workload>` | Description |
|--------------|-------------|
| `update` | System update (`softwareupdate -i -a`, Command Line Developer Tools) |

The `code`, `k8s`, `n8n`, `openclaw`, and `postgresql` workloads are
intentionally out of scope for the macOS 26 guest; use the Ubuntu Server
or Amazon Linux 2023 guests instead.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
