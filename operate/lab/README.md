# Lab setup

Standing a lab up on a machine, and the host-level settings a test host
needs to run unattended. These act on *this* host; the pool configuration that
ties hosts together lives in [`../pool/`](../pool/).

## Host-neutral entry points

Four dispatchers. Each detects the host platform and runs that host's copy of
the script from `framework/host/<host platform>/`, so the same command works everywhere:

```
pwsh operate/lab/Enable-TestAutomation.ps1                        # prepare this host for unattended runs
pwsh operate/lab/Disable-TestAutomation.ps1                       # ... and put those host settings back
pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost <host> # copy another pool host's test.config.yml
pwsh operate/lab/Remove-OrphanedVMArtifact.ps1                    # delete files left by VMs that are already gone
```

Arguments (`-WhatIf` among them) are forwarded to the per-host script,
which owns the behavior and documents it:
[macOS UTM](../../framework/host/macos.utm/README.md),
[Windows Hyper-V](../../framework/host/windows.hyper-v/README.md),
[Ubuntu KVM](../../framework/host/ubuntu.kvm/README.md). On Windows,
`Enable-TestAutomation` and `Sync-HostConfiguration` need an elevated
PowerShell.

The four scripts use the repository root two levels above `operate/lab/`
to load [`Yuruna.HostRedirect.psm1`](../../framework/automation/Yuruna.HostRedirect.psm1).
This module uses its own location to find the script for the host.

`Remove-OrphanedVMArtifact` only sweeps files whose VM is already gone. To
stop and unregister the test VMs *and* sweep, use
[`../Remove-TestVM.ps1`](../Remove-TestVM.ps1).

## Lab creation and storage

| Script | Purpose |
|---|---|
| `Start-Syzygy.ps1` | start the cache, stash, pool control and download agent VMs in that order, with pseudo locales enabled. The script checks storage first and prompts for missing values for local shares or an existing NAS. It tests the NAS account and password before storing them and asks for an IP address if this machine cannot resolve the NAS name. A run that cannot ask reports missing pool or stash settings before building any VM. Missing or unreachable image storage skips the download agent start. After startup, the pool VMs report their mounts over SSH and retry any missing mount. The stash service reports its mount over HTTP. A confirmed missing share fails the run with repair guidance. An older stash service without mount reporting produces a warning. The console shows prompts, outcomes, warnings, and failures. Use `-Verbose` for VM build and startup details. |
| `Stop-Syzygy.ps1` | run the service VM stop scripts in reverse startup order, then stop the configuration, Syzygy and host services and wait for the host service's host address beacon to exit, so no process holds files in the checkout; a test runner on this host starts the host service again at its next cycle when enabled |
| `Remove-Syzygy.ps1` | preview the saved lab-owned storage and lab folder paths, check the storage tags, and remove the confirmed Syzygy deployment. Report the shared NAS images path for manual removal |
| `Update-Syzygy.ps1` | take sudo authorization on macOS and Linux, then review the lab settings, then wait for a new upstream commit and run `Start-Syzygy.ps1` unattended after pulling it |
| `New-Lab.ps1` | create a lab: its storage layout, config and identity |
| `New-LocalLabStorage.ps1` | publish this machine's pool, stash, and images SMB shares and their scoped accounts |
| `Clear-LocalLabStorage.ps1` | withdraw those shares and accounts (leaves the data) |
| `Register-LabHost.ps1` | enroll this host: redeem the dashboard's 6-character Lab token for the internal authentication key |
| `Trace-LabTokenExchange.ps1` | show where a Lab token exchange stops, step by step, when `Register-LabHost.ps1` fails |
| `Receive-Netconsole.ps1` | Receives kernel messages over UDP from a host in [deep diagnostics mode](../../framework/host/ubuntu.kvm/README.md#deep-diagnostics-mode). Use `framework/host/ubuntu.kvm/Enable-DeepDiagnosticsMode.ps1 -NetconsoleTarget` on the sender. [Open and check the UDP port](../../framework/host/ubuntu.kvm/README.md#run-the-receiver) on the receiver. A firewall can discard messages without a warning. The receiver records the UTC arrival time in a separate log for each sender and UTC day in `~/.yuruna/netconsole`. The foreground process stops when you press Ctrl+C or the time in `-DurationSeconds` expires. |
| `Invoke-HostRepair.ps1` | repair a wedged hypervisor within a bounded budget: probe and reclaim owned runner processes on all three hosts, and start a stopped hypervisor on Hyper-V or KVM when the rung is available, then restore the service VMs and runner it disrupted. It never reclaims the runner that called it. `-WhatIf` previews with no lock, request or mutation; `-Resume` finishes an interrupted repair; `-DisposeObligation` records that the operator took over one it could not finish. Exit `0` healthy or repaired, `1` refused or failed before changing anything, `2` needs attention |
| `Invoke-HostUpdate.ps1` | ask for a host update from this host's shell, the same request the Diagnostics page's **Update host** queues; it sends nothing over HTTP and writes one queued row for the host controller. `-Scope restart` (the default) or `full`, `-DrainSeconds`, `-ExpectCommit`, and `-Drain now`, which ends the running cycle instead of waiting for it and exists only here; it never preempts another update. Refused, with nothing queued, when no controller holds its lock, for a scope the controller does not run, or while another host operation holds the host. It shows the request ID, the progress file (`data/runtime/host-update.state.json`) and the command to connect to the runner console. `-Release <id>` ends a claimed update: refused, naming the controller's process id, while a controller runs one that is not recovering; marks a recovering one and reports the verdict the controller writes within 60 seconds; with no controller, takes both locks, refuses while a step child of the update is alive (on Windows also while the shim's PowerShell upgrade may still run), ends the `full` scope's transient units (on macOS the process tree of its installer or `Enable-TestAutomation`) and removes its temporary sudoers rule, opens the runner gate, starts nothing and writes `released` with what was still owed. Exit `0` queued or released, `1` refused, `2` could not run |
| `Start-HostUpdateController.ps1` | the host controller, started by the shim from a private snapshot under `~/.yuruna/host-repair/host-controller/versions/` (on Windows `%ProgramData%\yuruna\host-controller\versions\`), never from the checkout; it claims queued host updates and runs their phases, continuing from the journal after any interruption -- see [Host update and the runner's console](../../docs/runner-outer-loop.md#host-update-and-the-runners-console). Exit `75` start again on the current snapshot, `76` another controller holds the lock, `77` run the PowerShell 7 upgrade (Windows), `1` anything else |
| `Invoke-HostUpdateStep.ps1` | one phase of a host update (`preflight`, `stop_runner`, `update_source`, `install`, `enable`, `start_listener`, `start_runner`), started detached by the controller. It reads the request journal and never writes it; its outcome is a result file in `<controller root>/work/<request id>/` (`schemaVersion`, `step`, `requestId`, `attempt`, `outcome`, `reason`, `remarks`, `operatorAction`, `protocol`, `commit`, `runnerConsole`, `reclaimed`, `detail`), written last, and a path outside that folder is refused. Exit `0` done, `2` done with remarks, `3` skipped, `1` failed or no result |
| `yuruna-host-controller-shim.sh` | the POSIX `sh` supervisor of the controller that `Enable-TestAutomation` deploys as `<controller root>/shim`; on KVM the system unit `yuruna-host-controller.service` runs it, and on macOS, which registers no job, an ordinary runner start from the desktop session starts it in a detached session of its own. It starts the controller from the snapshot `current` names, restarts it with a backoff, rejects a snapshot that dies three times without starting, and passes a stop on without ever killing the controller |
| `Start-HostUpdateSupervisor.ps1` | the Windows supervisor of the controller that `Enable-TestAutomation` deploys as `%ProgramData%\yuruna\host-controller\shim.ps1` and the scheduled task "Yuruna Host Controller" runs under Windows PowerShell 5.1: it starts the controller from the snapshot `current` names, restarts it with a backoff, rejects a snapshot that dies three times without starting, runs the PowerShell 7 upgrade the controller asks for with exit `77`, and ends only the controller process on a stop |
| `Set-HostRepairCredential.ps1` | provision what remote host repair and remote host update need: `-NewAuthority` creates the repair signing authority and operator credential for the pool control service in `/etc/yuruna/host-repair/`, `-ExportHostKey -HostID -OutputPath` writes one host's repair verification key, `-InstallHostKey -KeyPath` (or `-AuthorityDirectory`) installs it on that host, `-RemoveHostKey` withdraws it, `-NewUpdateSigningKey` creates the host update signing key for the pool control service and prints the public key line each host installs, `-InstallPoolControlRecord -PoolControlUrl` (with `-PublicKey` or `-AuthorityDirectory`) installs this host's pool control service record, `-RemovePoolControlRecord` deletes it, and no switch reports the state; never prompts and never prints a secret -- see [remote host repair](../../docs/pool-admin.md#remote-host-repair) and [remote host update](../../docs/pool-admin.md#remote-host-update) |
| `Start-HostAddressChurn.ps1` | Linux (Ubuntu KVM) only: force the bridge (`-BridgeName`, default `yuruna-br0`) to take a fresh DHCP lease every `-IntervalSeconds` (default 780) for `-Count` renewals (`0`, the default, runs until stopped), so a cycle can be shown to survive address changes; logs each renewal to `hostaddress.churn.log` in the runtime directory and refuses to start without the sudoers rule in `yuruna-churn.sudoers` |
| `yuruna-churn.sudoers` | the sudoers rule `Start-HostAddressChurn.ps1` needs: it lets the runner's account run only `nmcli --version` and `nmcli connection up yuruna-br0` as root without a password; its header shows how to install and verify it |
| `Start-CapturedRunner.ps1` | start a runner the installer stopped, with the options captured in the private `state.json` the installer printed (`-SnapshotPath`); refuses while a runner is already running, and on macOS needs the owner's desktop session |

```
pwsh operate/lab/Register-LabHost.ps1 -LabToken <code from the dashboard's Lab token tile>
```

`New-LocalLabStorage.ps1` calls `New-Lab.ps1` directly (same folder), and
is itself invoked by `install/Invoke-YurunaSetup.ps1`. `Clear-LocalLabStorage.ps1` is
run for you by [`../pool/ConvertTo-PoolWorker.ps1`](../pool/ConvertTo-PoolWorker.ps1)
when a standalone machine joins a lab.

`Start-Syzygy.ps1` and `Stop-Syzygy.ps1` resolve their sibling `../service`
directory from their own location, so an absolute invocation works from any
working directory. Common parameters such as `-WhatIf` and `-Confirm` are
passed to each service script.

New Syzygy storage roots contain a `syzygy.tag` file in each
`<LabFolder>/yuruna.pool` and `<LabFolder>/yuruna.stash`. Local storage
also tags `<LabFolder>/yuruna.images`. Each marker holds the SHA-256 hash
of the creating host's stable host ID. A later start keeps the marker with its
original storage root when it copies lab data. The shared NAS images directory
sits outside the lab folder and is left in place during removal.

Run `pwsh operate/lab/Remove-Syzygy.ps1` to remove the saved deployment. The
script reads the lab folder and lab-owned storage paths from the saved settings and
uses stored vault credentials for NAS access. A custom authentication provider
must support `Get-Password -ReadOnly`. The script previews those paths and
the active service VMs and files included in the teardown. Choose **1**
(Yes), then type the confirmation word (`CONFIRM` in English).

After confirmation the script checks each existing lab-owned storage root for
ownership. If a root has no tag or has a valid tag from another host, the
script lists the affected paths and requires a second Yes and confirmation
word before proceeding. A malformed or unreadable tag blocks removal.
Teardown stops the listed VMs and their services, releases this host's
mounts of the approved tiers, and deletes the confirmed roots. It removes a
named lab folder only if it contained an approved tier and is now empty.
The script reports an existing deployment binding that disagrees with the
saved storage settings. `-WhatIf` previews the saved locations.

Before deletion, the script lists the pool hosts that used the lab folder in
the last 24 hours. A pool host mounts pool storage only while a
cycle runs, so pause those hosts and let their current cycles end first: while a
host keeps the share mounted, the NAS empties the pool folder but keeps its name.
If the NAS retains children in a tier, the script keeps its tag for a retry
and reports the mounts that may still hold the files.

If the NAS keeps an empty tier directory busy, the script waits up to 30 more seconds.
If the directory stays on the NAS, the script shows a warning with the share path.
On a Samba server, use `smbstatus -L` and `smbstatus -b` to identify the client.
Release the mount on that client.
Run `Remove-Syzygy.ps1` again.
If the directory has no `syzygy.tag`, the script shows a second confirmation prompt.

After checking storage, `Start-Syzygy.ps1` checks each GitHub token it holds
with GitHub: the Git mirror PAT in `vault.yml` and `repositories.gitHubToken` in
`config/current/test.config.yml`. A token GitHub rejects stops the start, which names the
file that holds it and offers three choices: **1** enter a new token, **2**
remove it and continue without one, or **3** stop. Removing asks for the
confirmation word, and the start reports the change as `previous -> new`. A
start that cannot ask stops with the file to change. When GitHub cannot be
reached, the start warns and keeps the token. The start then runs with no token
or with a valid one.

Next, `Start-Syzygy.ps1` starts or reuses the Syzygy service
(`operate/service/Start-SyzygyService.ps1`), on `syzygyService.port`, 8081 by
default. It serves only what pool workers and service VMs read: the Syzygy
identity, the CA certificate, the framework archives, the test configuration
and the host aliases. It publishes no runner state, so a Syzygy host that runs no
cycle has no Pool hosts row. Its service VMs can appear in Extension
hosts under its host ID. The pool aggregator in the caching proxy polls
the Syzygy service and reports it at `/api/v1/syzygy`, where worker setup
finds the Syzygy host. A test runner on that host starts the host service on
port 8080 by default.

After the caching proxy starts, `Start-Syzygy.ps1` enrolls the proxy's Git
mirror signing key in this machine's `config/current/test.config.yml`, so hosts that join
the lab copy a valid key. A proxy that reports no address, or a
`vmStart.cachingProxyIPAddress` that names another proxy, leaves the key out with a
warning; a pool worker then continues without one and warns.

Both launchers show the saved pool and stash shares and accounts, and the
path to `vault.yml` when it contains the configured GitHub PAT. At
**Continue with current settings?**, choose **1** (Yes), press Enter, or
let the 30-second countdown end to keep those settings. Choose **2** (No)
to redefine the shares, accounts, passwords and PAT. Enter at the PAT
prompt keeps the stored token. An unattended start reuses complete
settings immediately.

On Ubuntu and macOS, an attended start displays a yellow box explaining why
it needs sudo before the settings review. If sudo asks for a password, enter
the login password for the account on this computer. The NAS passwords come
later. A terminal with cached authorization shows the reasons without asking
again. A preview or an unattended start skips the notice.

A new caching proxy may have no registered pool hosts yet. In that case CA recovery
reports zero hosts checked and zero failures. Once hosts register, rerun
`Start-Syzygy.ps1` on the Syzygy host to enroll them. A host that rejects
enrollment with a different internal authentication key needs the
[lab token recovery steps](../../docs/caching.md#42f6b05f-0038).

When changing a lab's storage folder, the previous local mounts stay
in place until the new shares are verified. If releasing a previous mount
reports that it is busy, close any file manager window or other process using
that mount and run the start again. The script does not force an unmount while
files may still be open.

The last line of `Start-Syzygy.ps1` output shows the **Lab dashboard** URL.
It appears only once pool workers can discover the lab.
The start waits, up to 5 minutes, until the pool aggregator confirms the
Syzygy service, its service registry lists every service that started, and
the dashboard serves the lab token. The line is green on a clean run and yellow
when startup reports a warning or error. A lab that does not become
discoverable fails the start with the reason, and no URL is shown.
On a Hyper-V external switch, the lab dashboard runs on the cache VM's own
LAN address. With host forwarding, use the forwarded address. A Syzygy host that
also runs the test runner shows its status page on the physical host's
address, on port 8080 by default.

`Start-Syzygy.ps1` names the VMs and their guest hostnames `yuruna-caching-proxy-N`,
`yuruna-stash-N`, `yuruna-pool-control-N`, and `yuruna-download-agent-N`. `N` is
the last octet of the host's LAN IPv4 address. On an IPv6-only host it is the
last hextet in lowercase hexadecimal without leading zeros. The guests get
their own addresses by DHCP. Start retires a previous suffixed deployment if
the address suffix changes. Stop prefers the names of active local Syzygy VMs and falls back to the recorded names. Stop any deployment
with the old `-service` names before the first start with the new naming scheme.

Before the pool control service starts, `Start-Syzygy.ps1` creates the Syzygy's pool when it
is missing. Its name is `syzygy-<host platform>-N` with the same `N`, for example
`syzygy-macos-159`. The pool control service tells new pool workers which pool to join.
A `default` pool from an older lab is left as it is.

The service pages show their VM name: the caching proxy page heading reads
`Caching proxy - yuruna-caching-proxy-N`, and the stash service, pool control service
and download agent headers read `Yuruna stash: yuruna-stash-N` and so on.

`Start-Syzygy.ps1` defaults the cache VM's MAC address
to `42:42:42:42:42:42` on Ubuntu KVM, `42:42:42:42:42:43` on Windows Hyper-V,
and `42:42:42:42:42:44` on macOS UTM. Pass `-MacAddress` to override the
default for that run.

A caching proxy rebuild enrolls its verified signing key on discovered pool
hosts through authenticated host control. To repair existing hosts through the
same lab entry point, run `pwsh operate/lab/Start-Syzygy.ps1`.
The proxy launcher enables recovery by default: it rebuilds the cache and
reports pending hosts without blocking the remaining service starts. Invalid
CA statements still stop startup. Existing CA pins remain in place until a
signed rotation verifies.

To restart the services at the next commit, run `pwsh operate/lab/Update-Syzygy.ps1`.
Answer the questions before the script starts to wait.
The script checks the settings and completes the initial setup if necessary.
The default interval between checks is 5 seconds.
Use `-IntervalSeconds` to change the interval.

On macOS and Linux, the script keeps sudo authorization valid during the wait.
On Windows, use an elevated session.
If the fetch or pull fails, the script stops without starting the services.
Otherwise, a new PowerShell process loads the updated code and runs `Start-Syzygy.ps1`.
With `YURUNA_NONINTERACTIVE=1`, the process does not ask questions.
The script returns the exit code from `Start-Syzygy.ps1`.

Walkthrough: [Lab operator](../../docs/lab-operator.md).

## Path base

For scripts in this directory,
`Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder`
returns the repository root and the path to `framework/runner/`.
To load a module before this call, use
`Join-Path $PSScriptRoot '../../framework/runner/modules/<name>.psm1'`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../../README.md)
