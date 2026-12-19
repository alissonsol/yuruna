# Windows 11 guest on Ubuntu KVM host

> Common setup pattern: see [Guest image setup](../../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Boots Windows 11 Pro (multi-edition x64) unattended on KVM/QEMU with
TPM 2.0 emulation, OVMF Secure Boot, and virtio-scsi/virtio-net for
performance.

Cross-host concepts: [Hosts -- ...](../../README.md).

## One-time

From `yuruna/framework/host/ubuntu.kvm/guest.windows.11`:

```
pwsh ./Initialize-GuestImage.ps1                        # stage Win11 ISO + virtio-win ISO
```

`Initialize-GuestImage.ps1` uses a staged x64 Windows 11 ISO first, then requests it
from the lab's download agent when available. When manual download is
needed, the script provides Microsoft's download page. Save the ISO at
`~/git/yuruna/data/image/windows.11/host.ubuntu.kvm.guest.windows.11.iso`
or use a `Win11*.iso` filename without an ARM marker in that directory.
The script adopts it on the next run. It also obtains the virtio-win driver
ISO through the agent or from the pinned Fedora download and verifies its
SHA-256 before publishing it.

## For each VM

```
pwsh ./New-GuestVM.ps1                           # default name: windows-11-01
pwsh ./New-GuestVM.ps1 -VMName myhost            # custom name
```

`New-GuestVM.ps1`:

1. Creates a fresh 64 G qcow2 disk under `~/git/yuruna/data/vms/<vmname>/`.
2. Renders `vmconfig/autounattend.xml` (substitutes the hostname) and
   wraps it in an autounattend.iso (Setup auto-detects this on any
   attached CD).
3. Defines + starts the VM with three CDs (Windows 11 install,
   virtio-win drivers, autounattend), q35 + UEFI Secure Boot (OVMF),
   swtpm 2.0 emulator, virtio-scsi disk, virtio-net NIC.

The Setup pass loads the virtio-scsi storage driver from the virtio-win
ISO via the `<DriverPaths>` block in autounattend.xml -- without this,
Setup hangs at "Where do you want to install Windows" because it can't
see the qcow2 disk.

## Defaults

| Knob   | Default |
|--------|---------|
| Name   | `windows-11-01` |
| RAM    | 8 GiB |
| vCPU   | min(host threads - 1, max(2, floor(host threads / 2))) on hosts with at least four threads |
| Disk   | 64 G qcow2 |
| User   | `ywuser1` / `password` (auto-logon on first boot) |
| Net    | libvirt `default` (NAT 192.168.122.0/24) |
| Access | OpenSSH Server enabled on first boot (port 22) + RDP |

The `ywuser1` / `password` credentials match the macOS UTM and Hyper-V
variants of `guest.windows.11`, so one test sequence targets the same
account across all supported hosts.
Product keys, edition switching and activation: [Windows 11 Unattended Configuration](../../windows.hyper-v/guest.windows.11/vmconfig/README.md).

## Reaching the guest

Once Setup completes (the FirstLogonCommands enable sshd):

```
virsh -c qemu:///system domifaddr <vmname>
ssh ywuser1@<ip>
# Or graphically:
virt-viewer --connect qemu:///system <vmname>
```

## Architecture support

x86_64 only. Windows 11 ARM64 on KVM aarch64 is technically possible
(via UUP-dump-assembled ISOs) but unsupported here. Use the macOS UTM
guest for ARM64 Windows 11.

## Next

[Windows 11 workloads](../../../guest/windows.11/README.md)

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
