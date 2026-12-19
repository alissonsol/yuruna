# Ubuntu Server 24.04 on Ubuntu KVM/libvirt

> Common setup pattern: see [Guest image setup](../../../../docs/guest-image-setup.md).
> This file documents only what's HOST/GUEST-specific.

Boots the Ubuntu Server 24.04 live-server ISO and runs subiquity
autoinstall against a CIDATA seed CD. Same boot sequence as the
Hyper-V and macOS UTM variants:
GRUB -> "Continue with autoinstall?" -> unattended install -> reboot
-> text-mode login at `yuuser24` / `<vault-managed>` (password expired on
first login). Architecture (amd64 / arm64) is picked from the host.

Cross-host concepts: [Hosts -- ...](../../README.md).

## One-time

```
pwsh ./Initialize-GuestImage.ps1                        # download / refresh live-server ISO
```

## For each VM

```
pwsh ./New-GuestVM.ps1                           # default name: ubuntu-server01
pwsh ./New-GuestVM.ps1 -VMName myhost            # custom name
pwsh ./New-GuestVM.ps1 -CachingProxyUrl http://192.168.122.10:3128
```

`New-GuestVM.ps1` renders the shared cloud-init base and overlay, builds a
seed ISO, creates the install target, and defines the domain via
`virt-install`. Read the script for the steps and the defaults it applies:
restating them here only guarantees they drift, and the overrides that are
not parameters cannot be documented as anything but "edit the script".

The first-boot password is managed by the authentication extension
(code at [`framework/runner/extension/authentication/`](../../../runner/extension/authentication/),
the persistent vault at `vault/current/vault.yml`;
see [Test Runner -- Nerd-Level Details](../../../../operate/read.more.md) for the
model). The autoinstall late-commands expire it, so the first
interactive login asks for current/new/retype before yielding a shell.
The SSH start sequence (`start.guest.ubuntu.server.24.ssh`) reads no
console: it types `yes` blind for "Continue with autoinstall?", answers the
same current/new/retype change over `ssh -tt` in its `sshWaitReady` step, and
commits the new password to the vault once a later SSH login succeeds.
For ad-hoc dev runs outside a cycle, set `$env:YURUNA_GUEST_PASSWORD`
to bypass the vault and use a known plaintext value.

## Reaching the guest

```
virsh -c qemu:///system list                         # confirm running
virsh -c qemu:///system domifaddr <vmname>           # discover the IP
ssh -i ../../../../data/ssh/yuruna_ed25519 yuuser24@<ip>
virt-viewer --connect qemu:///system <vmname>        # graphical console
```

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../../README.md)
