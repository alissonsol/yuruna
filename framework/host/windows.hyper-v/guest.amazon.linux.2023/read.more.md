# Amazon Linux 2023 guest on Windows Hyper-V host -- Nerd-Level Details

See [Hosts -- ...](../../README.md) for host prerequisites (Hyper-V, ADK
Deployment Tools for `oscdimg.exe`), VM sizing, and connectivity.
Amazon Linux 2023 --
[AL supported configurations](https://docs.aws.amazon.com/linux/al2023/ug/hyperv-supported-configurations.html).

## 1) Get the image

From an elevated PowerShell:

```
.\Initialize-GuestImage.ps1
```

One-time per host: install the ADK Deployment Tools (for
`oscdimg.exe`); confirm the path at the top of
[`../modules/Yuruna.Host.psm1`](../modules/Yuruna.Host.psm1).

On AMD64 this unpacks the publisher's Hyper-V VHDX, which ships zipped.
That platform is published for x86-64 only, so on ARM64 the script pulls
the ARM64 KVM cloud image instead and converts it to VHDX with
`qemu-img` -- which then also has to be installed
(`winget install SoftwareFreedomConservancy.QEMU`). The result carries
the same file name on both, so step 2 does not change.

## 2) Create the VM

```
.\New-GuestVM.ps1 amazon-linux01
```

Generates a cloud-init `seed.iso` from `vmconfig/`, creates a per-VM
folder under the Hyper-V default VHDX path (`(Get-VMHost).VirtualHardDiskPath`),
and places seed + VHDX there.

- Start the VM from Hyper-V Manager. Log in as the test user
  (default `yauser1`). The vault supplies the password. It expires at
  the first login. See [README.md](README.md).
- The `ec2-user` account accepts only SSH keys.
  [Cloud-init](../../vmconfig/amazon.linux.2023.base.user-data) sets up both accounts.
- If `dnf check-release-update` shows an update, upgrade the guest.
- `E_SHA=<sha256> /usr/local/lib/yuruna/fetch-and-execute.sh framework/guest/amazon.linux.2023/amazon.linux.2023.update.sh`
  installs the GUI and tools (cloud-init seeded `fetch-and-execute.sh`
  into `/usr/local/lib/yuruna/`; workloads pull from GitHub on demand). The
  fetcher requires the script's SHA-256; see
  [Supplying the digest by hand](../../../guest/README.md#supplying-the-digest-by-hand).
- `sudo reboot now` -- boots into the GUI.

**CHECKPOINT**: good moment for a Hyper-V checkpoint
named `VM Configured`. Optional: `sudo dnf install powershell -y`.

## Open issue -- GUI resolution

Contribution opportunity. The
[AL2023 TigerVNC tutorial](https://docs.aws.amazon.com/linux/al2023/ug/vnc-configuration-al2023.html)
path was tested (with the [TightVNC](https://www.tightvnc.com/download.php)
client) but 1920x1080 settings produced 1024x768.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
