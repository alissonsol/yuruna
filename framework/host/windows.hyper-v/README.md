# Windows Hyper-V Host Setup

One-time setup for a Windows host with Hyper-V. Cross-host concepts
(install-one-liner convention, post-install steps, optional Squid cache
VM, guest workload pattern) live in [Hosts -- ...](../README.md).

## Host architecture

AMD64 and ARM64 hosts are both supported. Each `Initialize-GuestImage.ps1` reads the
host architecture and downloads the matching installation image; Hyper-V has no
cross-architecture emulation, so the host's architecture is also the
guest's and there is no flag to force the other one. The image lands
under the same file name either way, so `New-GuestVM.ps1` is identical on both.

One guest needs an extra step on ARM64: Amazon Linux 2023 publishes no
ARM64 Hyper-V image, so its `Initialize-GuestImage.ps1` pulls the ARM64 KVM cloud
image and converts it to VHDX with `qemu-img`. The QEMU tools below are
not optional on either architecture, though -- Hyper-V boots VHDX and the
Ubuntu cloud image the extension-service guests share ships as qcow2, so
those convert on AMD64 too.

## Quick install (one line)

From a fresh **Windows PowerShell** (or `pwsh`):

```
$nc = if ($env:YurunaCacheContent) { "?nocache=$env:YurunaCacheContent" } else { "" }
irm "https://raw.githubusercontent.com/alissonsol/yuruna/refs/heads/main/install/Install-YurunaHyperVHost.ps1$nc" | iex
```

Installs PowerShell 7, Git, Windows ADK Deployment Tools (for
`oscdimg.exe`), QEMU tools (for `qemu-img`, used by every
extension-service `Initialize-GuestImage.ps1` and on ARM64 also by
`guest.amazon.linux.2023/Initialize-GuestImage.ps1`), and Tesseract OCR via `winget`;
enables **Microsoft-Hyper-V-All** via `dism.exe`; clones the repo to
`%USERPROFILE%\git\yuruna`; seeds `config\current\test.config.yml`. Idempotent;
elevation requested once. Disabling display timeout and screen lock
for unattended runs is a separate opt-in step -- run
[`Enable-TestAutomation.ps1`](Enable-TestAutomation.ps1) manually
after install, or let `pwsh install/Invoke-YurunaSetup.ps1` do it as one step of a
guided [standalone-host or lab setup](../../../install/README.md#guided-setup).

Then follow [Hosts -- ...](../README.md#install-one-liner-convention). On
Windows: step 2's reboot applies only when Hyper-V was just enabled;
step 4's hypervisor UI is Hyper-V Manager:

```
Start-Process virtmgmt.msc
```

Not auto-launched: Hyper-V Manager personalizes per user on first run,
and enterprise-managed machines may need interactive acknowledgment.
Prefer `pwsh` over `powershell.exe` afterward.

Manual walkthrough: [Windows Hyper-V Host Setup - Nerd-Level Details](read.more.md).

## The host controller

To update the host, select **Update host** on the Diagnostics page or run
`pwsh operate/lab/Invoke-HostUpdate.ps1`. The host controller continues to run
when it stops the runner and the listener.
The scheduled task **Yuruna Host Controller** runs the controller.
Each time you run `Enable-TestAutomation.ps1` as Administrator, the script
registers the task.

- The script copies
  [`operate/lab/Start-HostUpdateSupervisor.ps1`](../../../operate/lab/Start-HostUpdateSupervisor.ps1)
  to `%ProgramData%\yuruna\host-controller\shim.ps1`.
  It puts the first snapshot of the controller code in `versions\<hash>\`.
  The file `current` gives the snapshot name.
  The task starts the shim with administrator permissions.
  Administrators must own the directory, and only Administrators and SYSTEM can write to it.
  If the access list differs, the script refuses the directory without changing the permissions.
- It makes the task from [the task template](host-controller/yuruna-host-controller.task.xml).
  The task starts each time the account that runs the script logs on.
  It runs only during that session, with the highest permissions of the account and normal priority.
  The task runs one instance without a time limit, also on battery power.
  After a failure, the scheduler tries again each minute up to the maximum number of attempts.
  The task runs the shim in a hidden Windows PowerShell window.
- The script keeps the last registered definition in `task.xml` in the controller directory.
  It registers the task again only if the definition differs.
  If the task is active and the definition or shim changed, the script starts the task again.
  Otherwise, it starts the task. It waits up to 15 seconds for the controller lock.
  If registration, startup or lock acquisition fails, the script returns exit code 2.

The task starts at logon, so after a restart of Windows a host update continues only once
the test account logs on again; nothing here configures automatic logon. The controller
and every phase it runs hold the account's Administrator token, as a runner an operator
starts does. Read the shim and the controller in `shim.log` and `controller.log` in the
controller folder.

The shim restarts the controller by the same rules as on KVM (at once after exit 75, 30
seconds after 76, otherwise after 10 seconds doubling to 60, and three deaths of a
snapshot that never started reject it). On exit 77 it runs the PowerShell 7 upgrade the
controller asked for in `pwsh-upgrade.request`, an installer copy that must lie under
`%ProgramData%\yuruna`, bounded at 20 minutes, writes `pwsh-upgrade.result`, and starts the
controller again. A `stop` file in the controller folder makes it end its controller alone
and exit; that is how Enable restarts the task and Disable removes it without ending the
runner, the listener or the console the controller started.

The console of a runner the controller started is a window of its own on the desktop of
the test account: open it at the machine, or over a remote desktop connection to that
session. Ctrl+C there stops the runner as it stops one started by hand.

After the source update, the `full` scope runs the installer from the checkout.
It also runs `Enable-TestAutomation.ps1 -SkipPoolStorage -NoOperatorPrompt`.

The controller copies `install\Install-YurunaHyperVHost.ps1` to a new directory,
`%ProgramData%\yuruna\host-update-<request id>-<attempt>`.
Only Administrators and SYSTEM can write to this directory.
The controller verifies the hash of the copy. It runs the copy in PowerShell 7
with `-Unattended -YurunaDir <checkout>`. The controller removes the copies
when the update ends.

In unattended mode, the installer does not ask questions or run Git commands on the checkout.
It does not stop processes or change `data` or the test VMs.
If the runner is active, installation fails with `runner_present`.
It opens no window, editor or shell. It exits without a delay.

If winget offers a newer PowerShell 7, the installer records this information.
The controller stops the listener and exits with code 77. The shim runs
`Install-YurunaHyperVHost.ps1 -Unattended -UpgradePowerShell` from the copy
in Windows PowerShell. If the upgrade fails, the installer reports the failure
and the previous version continues to run.

If the installer had to enable Hyper-V, the runner cannot start.
The update ends with `reboot_required`. Start Windows again.
Then start the runner.

`Enable-TestAutomation.ps1 -NoOperatorPrompt` does not install modules.
It examines the scheduled task without registering it or starting it again.

`Disable-TestAutomation.ps1` refuses, changing nothing, while a host update is running or
recovering, or while the request journal cannot be read, which could hide one. An update the
controller claims while the task is being stopped (or a journal that can no longer be read)
is found when the task has stopped: the task is started again to continue it, and the
script refuses the same way. When that start fails, it keeps the task and the controller
folder, says so in the list of what it left, and goes on with the rest. Otherwise it stops
and removes the task and, once no controller holds its lock, the controller folder.

<a id="optional-squid-cache-vm"></a>

## Optional: cache VM

See [Hosts -- ...](../README.md#optional-cache-vm) and
[Caching](../../../docs/caching.md). Once the caching proxy is
running, the Ubuntu Server `New-GuestVM.ps1` scripts auto-detect it and
inject the proxy URL into the seed ISO.

<a id="next-create-a-guest-vm"></a>

## Next: Create a guest

- [Amazon Linux 2023](guest.amazon.linux.2023/README.md)
- [Ubuntu Server 24.04](guest.ubuntu.server.24/README.md)
- [Ubuntu Server 26.04](guest.ubuntu.server.26/README.md)
- [Windows 11](guest.windows.11/README.md)

Read more: [Windows Hyper-V Host Setup - Nerd-Level Details](read.more.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../../README.md)
