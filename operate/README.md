# Yuruna Test Runner

Continuous cycle across hosts and guests. For the internal
architecture (modules, directories, sequences, extension API) see
[Test harness architecture](../docs/test-harness.md).

## What it does

See [Test harness architecture](../docs/test-harness.md) for a summary of the cycle.
At the first failure, the runner copies the diagnostic files to `data/log/` and sends a Resend notification.
The value of `cycle.stopOnFailure` determines whether the runner keeps the VM.

With `stopOnFailure: true`, the runner writes
`data/runtime/diagnostic-preserve.json` before it collects the failure data.
The runner pauses to prevent automatic recovery, repair or a new cycle from replacing the VM.
The VM and marker survive runner shutdown.
Remove the marker from the configured
runtime directory, or explicitly set `cycle.stopOnFailure: false`, to
release the hold. Invalid markers or unreadable configuration keep the hold.

Ubuntu and Amazon Linux seeds retain a bounded persistent kernel journal;
after recovering access, use `sudo journalctl -k -b -1` to inspect the previous
boot. See [guest evidence](../docs/system-diagnostic.md#423ef7f5-0014) for
upload behavior and limits.

## Where the scripts are

Use the commands in `operate/` for daily work.
Run each command from the root of the checkout.

| Task | Command or directory |
| --- | --- |
| Start the runner | `pwsh operate/Start-TestRunner.ps1` |
| Run one cycle | `pwsh operate/Invoke-ProjectCycle.ps1` |
| Examine one sequence | `pwsh operate/Debug-TestSequence.ps1` |
| Test the configuration | `pwsh operate/Test-RunnerConfig.ps1` |
| Test the proxy | `pwsh operate/Test-CachingProxy.ps1` |
| Add a user | `pwsh operate/New-LocalTestUser.ps1` |
| Remove a test VM | `pwsh operate/Remove-TestVM.ps1` |
| Prepare a lab | [`operate/lab/`](lab/) |
| Manage a pool | [`operate/pool/`](pool/) |
| Start or stop a service | [`operate/service/`](service/) |
| Test the host | [`operate/check/`](check/) |

The runner loads its [modules](../framework/runner/modules/) from `framework/runner/`.

## Prerequisites

Same as the host setup -- see
[macOS UTM ...](../framework/host/macos.utm/README.md) or
[Windows Hyper-V ...](../framework/host/windows.hyper-v/README.md).
Windows requires elevation; macOS does not.

## Host setup

Four host-neutral entry points. Each detects the host and runs that host's
copy of the script from `framework/host/<host platform>/`, so the same command works on
every host:

```
pwsh operate/lab/Enable-TestAutomation.ps1                        # prepare this host for unattended runs
pwsh operate/lab/Disable-TestAutomation.ps1                       # ... and put those host settings back
pwsh operate/lab/Sync-HostConfiguration.ps1 -ReferenceHost <host> # copy another pool host's test.config.yml
pwsh operate/lab/Remove-OrphanedVMArtifact.ps1                    # delete files left by VMs that are already gone
```

Arguments (`-WhatIf` among them) are forwarded to the per-host script, which
owns the behavior and documents it:
[macOS UTM](../framework/host/macos.utm/README.md),
[Windows Hyper-V](../framework/host/windows.hyper-v/README.md),
[Ubuntu KVM](../framework/host/ubuntu.kvm/README.md). On Windows,
`Enable-TestAutomation` and `Sync-HostConfiguration` must be run from an
elevated PowerShell.

`Remove-OrphanedVMArtifact` only sweeps files whose VM is already gone. To stop
and unregister the test VMs *and* sweep, use `pwsh operate/Remove-TestVM.ps1`.

## Configuration

Run `pwsh operate/Test-RunnerConfig.ps1` from the checkout root to create the
owner-only current copy. Edit `config/current/test.config.yml` to configure
this host.

Most operators only set `repositories.frameworkUrl`,
`repositories.projectUrl`, `hostService.port`, and `cycle.stopOnFailure`.
Notification credentials live in
`config/current/transports.yml` -- see the
"Notifications (Resend)" section below.
Full key table, defaults, and behavioral notes:
[Test Runner](read.more.md).

Which guests run, and in what order, comes from the `sequences:` list in
`test/test.runner.yml` in the project repository; `guestSequence` in
`test.config.yml` is the fallback, read only when that file resolves no plan.
Either way any `guest.<name>` is valid as long as
`framework/host/<short-host>/<guestKey>/` exists on the current host -- the runner
discovers guests by folder, not a hard-coded list. Adding a new guest = creating
the folder with `Initialize-GuestImage.ps1` + `New-GuestVM.ps1`; no harness code change.

### Notifications (Resend)

1. Create a free account at [resend.com](https://resend.com) and an
   [API key](https://resend.com/api-keys).
2. Copy
   `config/template/transports.yml.template` to
   `config/current/transports.yml` (gitignored). Fill
   `transports.resend.apiKey` and `transports.resend.fromEmail`, then
   add subscribers under `subscribers["cycle.failure"]` (one entry per
   recipient). Leave `subscribers["config.smoke"]` empty unless you
   want validator runs to deliver mail. Full setup walkthrough:
   [Test Runner](read.more.md#notifications-resend--full-setup).

### Validate

```
pwsh operate/Test-RunnerConfig.ps1            # Live notification send
pwsh operate/Test-RunnerConfig.ps1 -SkipSend  # Skip the send
```

Each check prints `[PASS]`, `[WARN]`, or `[FAIL]`.

<a id="remote-caching-proxy-service"></a>

## Remote caching proxy

The runner auto-discovers a local cache VM. Point at a remote
proxy by setting `vmStart.cachingProxyIPAddress` in `config/current/test.config.yml`
(or on the status page) -- it is probed first at cycle start and wins
when its `:3128` answers. The session-scope alternative is the env
var, consulted only when the config key is empty or unreachable:

```
$Env:YURUNA_CACHING_PROXY_SERVICE_IP = '10.0.0.5'
pwsh operate/Start-TestRunner.ps1
```

Setup, monitoring, SSL-bump, and offline replay:
[Caching](../docs/caching.md). Test-harness wrappers:
[Caching proxy operator guide](../docs/caching.md#42f6b05f-003c).

## Usage

```
pwsh operate/Start-TestRunner.ps1                       # default
pwsh operate/Start-TestRunner.ps1 -NoGitPull            # dev mode
pwsh operate/Start-TestRunner.ps1 -NoHostService      # headless
pwsh operate/Start-TestRunner.ps1 -CycleDelaySeconds 60
pwsh operate/Start-TestRunner.ps1 -LogLevel Debug
```

`logLevel` (Error|Warning|Information|Verbose|Debug) controls which
PowerShell streams reach the console; each level cascades down from Error
(highest priority). The default `Information` keeps progress narration
visible; `Error` shows only errors. See
[Test Runner](read.more.md). While the runner is active, open its status page at
`http://localhost:8080/status/`. See [Test harness architecture](../docs/test-harness.md).

<a id="host-pools"></a>

## Pools

Run several hosts as one **pool** that shares assigned test sequences and reports
together. Default-off -- a host with no `pool` config runs standalone. To create a pool
and assign already-developed test sequences to it, see the operator guide
[Pool administration guide](../docs/pool-admin.md).

## Sequences and screenshots

- Test sequences are YAML under `framework/runner/sequences/` (framework-generic)
  or `data/work/project/<...>/test/` (project-specific), dispatched via the
  cycle planner. Full architecture: [Test Modules](../framework/runner/modules/README.md).
  Action reference + per-host
  [Yuruna.Host](../framework/host) contract notes (snapshot + rename behavior,
  screen I/O divergence): [Actions and host contracts](../docs/test-sequences.md).

## Logging

Each cycle writes `data/log/{cycleStartTimeUtc}.{hostname}.{gitCommit}.html`
(gitignored; linked from the status page). Exit codes:
[Test harness architecture](../docs/test-harness.md#exit-codes).

Read more: [Test Runner](read.more.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
