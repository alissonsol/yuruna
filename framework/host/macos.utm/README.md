# macOS UTM Host Setup

One-time setup for a macOS host with UTM. Cross-host concepts
(install-one-liner convention, post-install steps, optional Squid cache
VM, guest workload pattern) live in [Hosts -- ...](../README.md).

## Quick install (one line)

From a fresh **Terminal**:

```
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/macos.utm.sh)"
```

Installs Command Line Tools for Xcode, Homebrew, `git`, `pwsh`, `tesseract`, `tmux`, and UTM;
clones the repo to `~/git/yuruna`; seeds `config/current/test.config.yml`.
Idempotent; prompts for your macOS password once. Disabling display
sleep and screensaver lock for unattended runs is a separate opt-in
step -- run [`Enable-TestAutomation.ps1`](Enable-TestAutomation.ps1)
manually after install, or let `pwsh install/Invoke-YurunaSetup.ps1` do it as one step
of a guided [standalone-host or lab setup](../../../install/README.md#guided-setup).

After the script finishes, follow the steps in
[Hosts -- ...](../README.md#install-one-liner-convention). macOS notes:

- Step 1 (new shell): Apple Silicon -- `eval "$(/opt/homebrew/bin/brew shellenv)"`;
  Intel -- `/usr/local`.
- Step 4 (launch hypervisor): `open -a UTM`.
- Step 5 -- both TCC grants (Accessibility, Screen Recording) covered in
  [Hosts -- ...](../README.md#install-one-liner-convention).

  `Enable-TestAutomation.ps1` also flips `AppleSpacesSwitchOnActivation`
  to `false` so UTM activation during a keystroke sent through the Apple Virtualization framework doesn't
  yank you off another Space. One manual step the script doesn't
  automate (Dock plist edits are fragile): right-click UTM in the Dock
  -> Options -> Assign To -> All Desktops. With both, a long
  `Start-TestRunner` can run on Space 1 while you debug in VS Code on
  Space 2. See
  [macOS UTM Host Setup - Nerd-Level Details](read.more.md#running-across-macos-spaces-desktops).

Manual walkthrough of the installer: [macOS UTM Host Setup - Nerd-Level Details](read.more.md).

## System requirements

The installer's tested baseline is **macOS 26+ (Tahoe)**, **Apple
Silicon (arm64)**, **16+ physical cores**, **32 GB+ RAM**, and
**512 GB+ free disk**. A preflight check warns and prompts for
confirmation if any is unmet; continuing is permitted but UNTESTED.
See [System requirements preflight](../../../docs/install.md#system-requirements-preflight).

## The host controller

To update the host, select **Update host** on the Diagnostics page or run
`pwsh operate/lab/Invoke-HostUpdate.ps1`. The host controller continues to run
when it stops the runner and the listener. macOS does not register a job for the controller.
When you run `Enable-TestAutomation.ps1` at the machine, the script does these tasks.

- It copies
  [`operate/lab/yuruna-host-controller-shim.sh`](../../../operate/lab/yuruna-host-controller-shim.sh)
  to `~/.yuruna/host-repair/host-controller/shim`.
  It puts the first snapshot of the controller code in `versions/<hash>/`.
  The file `current` gives the snapshot name.
- It uses the password you supplied to install
  `/etc/sudoers.d/yuruna-host-update-access`. It uses `visudo -cf` for verification
  and replaces the entry if the text differs. This entry lets the test account
  run only these two commands without a password.
  - `/usr/bin/tee /etc/sudoers.d/yuruna-host-update`
  - `/bin/rm -f /etc/sudoers.d/yuruna-host-update`
- If installation of the entry fails, the script returns exit code 2.
  The host then offers only the `restart` scope.
- If the shim changed and no controller accepted an update, the script ends the controller session.
  The next runner starts the new shim. During an update or if the script
  cannot read the request journal, the controller session stays active.
  The file `session-restart-pending` beside the shim records the pending change.

After the update ends, run the script again. If the journal shows no active
update, the script ends the session.

To start the controller, run `pwsh operate/Start-TestRunner.ps1` in a terminal
in the desktop session. Do not use SSH. If the controller lock is free,
the runner starts the controller in a detached `tmux` session with the name
`yuruna-controller`. If the host has no `tmux`, the runner uses `screen`.
The `Host controller:` line gives the result.

The session gets the environment of the runner without the `YURUNA_*` variables,
except for `YURUNA_SKIP_*`. These settings apply to the controller and to
the runner that it starts.

An active runner cannot start the controller. A second runner takes control
and stops the test during the cycle. Until the controller starts, the
Diagnostics page shows `controller_absent`.

1. If the runner is active, select **Pause after cycle** on the status page or wait for the cycle to end.
2. Press Ctrl+C to stop the runner.
3. Start the runner again in a terminal in the desktop session.

Use this command to see the controller session.

```
tmux -L yuruna-controller attach -t yuruna-controller
screen -r yuruna-controller
```

`Ctrl+B`, `D` (or `Ctrl+A`, `D` under `screen`) leaves it running. Ctrl+C in the runner's
own terminal does not reach it, but a logout or a restart of the Mac ends it, and nothing
starts it again until you start the runner again; meanwhile the Diagnostics page says
`controller_absent`. The controller and the runner it starts are meant to hold the privacy
grants of the terminal application you started that first runner from, so start it from the
terminal that holds them. When the controller reads its session as unusable (an SSH login, not the
desktop session, or a grant read as denied), a host update is refused with
`session_unusable`: end the session with
`tmux -L yuruna-controller kill-session -t yuruna-controller` (under `screen`,
`screen -S <pid>.yuruna-controller -X quit` with the id `screen -ls` lists), stop a running
runner after its cycle, and start the runner again from a granted terminal. The console of a runner the controller started is another `tmux`
session: `tmux -S ~/.yuruna/host-repair/host-controller/runner-console.sock attach`. A host
without `tmux` starts that runner without a console and says so in the update's remarks.

If a host update is interrupted by a logout or a restart, start the runner once more from
a terminal of the desktop session: the start refuses at the closed runner gate, starts the
controller first, and the controller continues the update. From a remote login, end the
update instead with `pwsh operate/lab/Invoke-HostUpdate.ps1 -Release <id>`. When no controller
holds its lock at the gate, the refusal takes one of three forms. Usually no controller
runs: it repeats the `Host controller:` line and names both ways on, a start from a terminal
of the desktop session or `-Release`. When the start's step found a controller running or
started one, and the lock now reads free, that controller is between two runs and its shim
starts it again shortly, so the refusal names only `-Release`. When the step found or
started one and the lock now cannot be read, the refusal says it is not known whether a
controller continues the update, and names both ways on.

`Disable-TestAutomation.ps1` refuses, changing nothing, while a host update is running or
recovering, or while the request journal cannot be read, which could hide one; a queued one
does not block it. Otherwise it ends the `yuruna-controller` session (refusing, and keeping
every file, when the controller claimed an update meanwhile or the journal can no longer be
read), waits up to 30 seconds for the controller's lock to be free, removes the controller
folder, and then removes a temporary sudoers rule a `full` host update may have left and the
sudoers entry. It does all of this whether or not a captured state exists, and keeps the rule and
the entry while a controller may still run.

### The full scope

A host update with the scope `full` also runs the installer of the checkout
(`install/macos.utm.sh --unattended`) and `Enable-TestAutomation.ps1 -SkipPoolStorage
-NoOperatorPrompt`, after the source update and before the listener and the runner start
again. The Diagnostics page offers it while the controller's own probe passes: it writes a file
holding only a comment to `/etc/sudoers.d/yuruna-host-update` through the entry and removes
it, with `sudo -n -k`. The controller probes when it starts, every ten minutes while the
probe fails, and immediately before it claims a `full` request, so an entry installed while
the controller runs is found without a restart. Before a claim it probes one request at most
once a minute (a refused claim leaves the request queued, and it is tried again), and it
never probes while an update is claimed or the request journal cannot be read. For each of the two phases the controller
writes the temporary rule `/etc/sudoers.d/yuruna-host-update`,
`<account> ALL=(ALL:ALL) NOTAFTER=<UTC time>Z NOPASSWD: ALL`, checked by `visudo -cf` and
confirmed with `sudo -n -k true`. Its own date ends it at the phase's bound (40 minutes for
the install, 10 for the settings) plus two minutes, which is what ends it after a logout,
when no controller runs; the step removes it as soon as the work ends, and so do restore,
`-Release` and `Disable-TestAutomation.ps1`. The installer and the settings run as the test
account with standard input closed, and none of their `sudo` calls can ask for a password:
the installer's own carry `-n`, and both run with `NONINTERACTIVE=1` and
`SUDO_ASKPASS=/usr/bin/false`, so a `sudo` that Homebrew starts by itself, without `-n`,
fails at once. The step ends their process tree at the bound, root members with
`sudo -n /bin/kill` while the rule is in force.

In unattended mode, the installer does not ask questions or run Git commands on the checkout.
It does not stop processes or change `data` or the test VMs.
If the runner is active, installation fails with `runner_present`.
UTM and the service VMs continue to run. The installer does not open the
Command Line Tools dialog or install Homebrew.

If `sudo -n true` fails, the installer reports `not_elevated`.
It reports `not_provisioned` if the checkout, PowerShell, Homebrew or
`/Applications/UTM.app` is missing. Homebrew must be in `/opt/homebrew` or
`/usr/local`. If the Command Line Tools are missing, the installer reports
`clt_missing`.

The installer keeps the Homebrew pins. It defers the UTM cask upgrade
until an attended installation (`utm_upgrade_deferred`). If `brew update`
fails, the installer records `brew_update_failed`.

The listener and controller still use the previous PowerShell keg.
The installer sets `HOMEBREW_NO_INSTALL_CLEANUP=1` and does not run
`brew cleanup`. This keeps the keg until the next attended installation.
After a PowerShell upgrade, the controller stops the listener.
The controller starts again with the new PowerShell version before it applies the settings.

<a id="optional-squid-cache-vm"></a>

## Optional: cache VM

See [Hosts -- ...](../README.md#optional-cache-vm) and
[Caching](../../../docs/caching.md).

The cache VM uses UTM's QEMU **bridged networking** on an Ethernet
default route -- it gets its own DHCP-assigned IP on the host's LAN,
identical in shape to the Hyper-V Yuruna-External vSwitch path, and
Squid sees real client IPs at TCP level with no host-side TCP
forwarder layer. On a Wi-Fi-only default route `New-GuestVM.ps1` builds it
on the UTM Shared Network (NAT) instead, and `Start-CacheVM.ps1` forwards host
ports to it.

- **Local install VMs** on VZ Shared NAT reach the cache through VMnet's
  outbound NAT to the LAN IP. `guest.ubuntu.server.24/New-GuestVM.ps1` delegates
  to `Resolve-CachingProxyUrl` and injects e.g.
  `http://192.168.7.150:3128` into the autoinstall seed ISO.
- **Remote LAN hosts** set `vmStart.cachingProxyIPAddress: <cache-lan-ip>` in
  their `config/current/test.config.yml` (probed first at cycle start) -- or
  `YURUNA_CACHING_PROXY_SERVICE_IP=<cache-lan-ip>` before `Start-TestRunner.ps1`
  on hosts whose config key is empty; a populated, reachable config
  value outranks the env var. The cache's LAN IP is printed in the
  summary line of `operate/service/Start-CacheVM.ps1`.
- **If the cache VM is `started` but no `:3128` answer is found on the
  host's LAN `/24`**, `New-GuestVM.ps1` exits 1 rather than silently falling
  back -- typically a Wi-Fi AP that filters the cache's
  locally-administered MAC. Switch to Ethernet or rebuild on a network
  that allows it.

Only the Wi-Fi Shared NAT configuration uses forwarders.
`operate/service/Repair-CachingProxyForwarder.ps1` tests the connection
and updates the state file. `operate/service/Stop-CacheVM.ps1` removes
the forwarders.

<a id="next-create-a-guest-vm"></a>

## Next: Create a guest

- [Amazon Linux 2023](guest.amazon.linux.2023/README.md)
- [macOS 26](guest.macos.26/README.md)
- [Ubuntu Server 24.04](guest.ubuntu.server.24/README.md)
- [Ubuntu Server 26.04](guest.ubuntu.server.26/README.md)
- [Windows 11](guest.windows.11/README.md)

Read more: [macOS UTM Host Setup - Nerd-Level Details](read.more.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
