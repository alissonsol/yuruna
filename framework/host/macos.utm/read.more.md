# macOS UTM Host Setup - Nerd-Level Details

The one-line installer in [macOS UTM ...](README.md) automates the steps
below. This walkthrough reproduces them by hand for audit / learning.

## 1) Install Homebrew

Latest instructions at [brew.sh](https://brew.sh/):

```
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
```

Open a new terminal so `brew shellenv` lands on `PATH`. Apple Silicon ->
`/opt/homebrew`; Intel -> `/usr/local`. Homebrew depends on the Xcode CLI
tools -- macOS prompts when missing, or trigger explicitly:

```
xcode-select --install
```

## 2) Install Required Tools

```
brew install --cask utm
brew install git powershell tesseract openssl qemu wget tmux
```

- `utm` -- [UTM](https://mac.getutm.app/) VM host, built on QEMU.
- `git` -- clone the repo.
- `powershell` -- `pwsh` runs every script under `operate/`.
- `tesseract` -- OCR for [Test.Tesseract.psm1](../../runner/modules/Test.Tesseract.psm1).
- `qemu` -- `qemu-img` for disk image resizing in `Initialize-GuestImage.ps1`.
- `openssl` / `wget` -- image-fetch and cloud-init preparation.
- `tmux` -- the detached session a runner start creates for the host controller, and the
  console of a runner a host update starts. Without it, `screen`, where the Mac has it, holds the
  controller's session and that runner starts without a console.

## 3) Clone the Yuruna Repository

```
mkdir -p ~/git
git clone https://github.com/alissonsol/yuruna.git ~/git/yuruna
```

## 4) macOS Permissions for the Test Harness

The harness sends keystrokes to UTM VMs without requiring focus, via
the Accessibility API (`AXUIElementPostKeyboardEvent`), which needs
explicit permission.

Grant **Accessibility** to your terminal app at **System Settings >
Privacy & Security > Accessibility**. Without it, the harness falls
back to AppleScript/CGEvent, which needs UTM focused and breaks when
other windows steal focus.

QEMU-backend guests can opt into a `-vnc` argument in
`AdditionalArguments` for a VNC transport that sends keystrokes and
reads the framebuffer over TCP, bypassing AppKit: no focus, no
Space-pinning, no Accessibility prompt. `guest.windows.11` uses QEMU
but ships with empty `AdditionalArguments` -- to opt in, follow the
comment in its `config.plist.template`.

### Per-VM VNC port architecture

A hard-coded `-vnc 127.0.0.1:0` (TCP 5900) on every VM would let the
capture path silently grab whichever QEMU bound 5900 first, so a stale
VM could hijack a screenshot meant for another. The harness therefore
derives a unique display number from the VM name:

- Producer: each guest's `New-GuestVM.ps1` imports `Get-VncDisplayForVM`
  and substitutes `__VNC_DISPLAY__` (10..89, port 5910..5989) into its
  `config.plist.template`.
- Consumers: `Get-UtmScreenshot` and `Connect-Vnc` (in
  [`Yuruna.Host.psm1`](modules/Yuruna.Host.psm1)
  and [`Test.SequenceEngine.psm1`](../../runner/modules/Test.SequenceEngine.psm1))
  call the same helper.

Adding a new QEMU+VNC guest = copy the `-vnc 127.0.0.1:__VNC_DISPLAY__`
template line; producer and consumer pick up the port automatically.

The Ubuntu Server templates also put the guest's serial console at the VNC
port plus 1000 and QEMU's monitor at plus 2000 (`__SERIAL_PORT__` and
`__MONITOR_PORT__`, from `Get-UtmConsolePortForDisplay`).
`Set-VncDisplayInBundle` moves them with the display, and
`Find-FreeVncDisplay` hands out a display only when all three ports bind.
What reads them is in
[docs/host-macos.md](../../../docs/host-macos.md#42885ada-0011).

### Running across macOS Spaces (desktops)

QEMU+VNC guests are Space-independent end-to-end: capture and
keystrokes flow through TCP. The Apple-backend guest (`guest.macos.26`)
captures via `screencapture -l <windowID>`; the
windowID lookup uses `kCGWindowListOptionAll` to find UTM windows on
other Spaces, and `Enable-TestAutomation.ps1` flips
`AppleSpacesSwitchOnActivation` so UTM activation doesn't yank the
view across Spaces. Keystrokes sent through the Apple Virtualization framework still take focus -- for the cleanest
cross-Space behavior, right-click UTM in the Dock -> Options -> Assign
To -> All Desktops.

## 5) Disable Display Sleep and Screen Lock

When the display blanks, UTM captures return black and OCR fails. The
helper disables display sleep, screensaver idle, and the screen-lock
password requirement via `pmset` and `defaults`. It also sets
`disablesleep`, so a MacBook host keeps running its cycle with the lid
closed instead of suspending every guest:

```
cd ~/git/yuruna/framework/host/macos.utm
pwsh ./Enable-TestAutomation.ps1
```

`-WhatIf` previews changes. Idempotent; requires `sudo` for `pmset`.

## 6) Seed the Test Config

```
cd ~/git/yuruna
pwsh operate/Test-RunnerConfig.ps1
$EDITOR config/current/test.config.yml
```

## 7) First Launch of UTM

```
open -a UTM      # surfaces any first-run dialogs
```

<a id="8-optional-squid-cache-vm"></a>

## 8) Optional: cache VM

See [Hosts -- ...](../README.md#optional-cache-vm) and
[Caching](../../../docs/caching.md). After provision,
double-click
`~/.yuruna/guest.nosync/yuruna-caching-proxy-service.utm` to register
the bundle with UTM and start the VM.

## 9) Run the Test Harness

```
pwsh ~/git/yuruna/operate/Start-TestRunner.ps1
```

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
