# Service lifecycle

Start / stop pairs for the long-lived services a lab host runs. Every
script here is operator-facing and safe to run by hand from the repo
root:

| Pair | What it manages |
|---|---|
| `Start-CacheVM.ps1` / `Stop-CacheVM.ps1` | the cache VM running Squid and the host proxy settings that point at it |
| `Start-StashVM.ps1` / `Stop-StashVM.ps1` | the stash VM and its service marker |
| `Start-DownloadAgentVM.ps1` / `Stop-DownloadAgentVM.ps1` | the download agent VM and its pool claim |
| `Start-PoolControlVM.ps1` / `Stop-PoolControlVM.ps1` | the pool control VM that hosts the pool administration UI |
| `Start-ConfigurationService.ps1` / `Stop-ConfigurationService.ps1` | the in-process configuration service (no VM) |

[`Start-HostService.ps1`](Start-HostService.ps1) /
[`Stop-HostService.ps1`](Stop-HostService.ps1) complete the set: the host
service, the HTTP server on `hostService.port` (8080 by default) that
publishes this host's status UI and runner state to the pool (no VM of its
own). `Start-HostService.ps1 -NonDestructive -Port <n>` is the non-destructive
start a host operation uses: it never stops a process, never takes a port from
another owner, and never clears control state, and it reports its outcome by
exit code and by the result file named with `-ResultPath`.

[`Start-SyzygyService.ps1`](Start-SyzygyService.ps1) /
[`Stop-SyzygyService.ps1`](Stop-SyzygyService.ps1) run the Syzygy service on
`syzygyService.port` (8081 by default), the same server started with
`-Role Syzygy`. It serves only what pool workers and service VMs read:
`/livecheck`, `/syzygy.json`, `/ca.crt`, the framework archives and their
digest, `/control/test-config`, `/control/host-aliases`,
`/control/vault-credential`, `runtime/host.registration.json` and
`/yuruna-repo/`, for GET and HEAD only. It publishes no runner state, so the
machine it runs on is not a pool host unless it also runs the test runner. Its
state lives in `<runtime>/syzygy-service/`. `Start-Syzygy.ps1` and every
service VM start run it, because the service VMs build from it; the pool
aggregator polls it for `/api/v1/syzygy`.

Two caching proxy operations sit alongside the pair that owns that VM:

| Script | What it does |
|---|---|
| `Move-SquidCache.ps1` | hand the caching proxy over to another host in the lab |
| `Repair-CachingProxyForwarder.ps1` | macOS/UTM: re-verify the cache VM is reachable on the LAN and refresh its state file |

```
pwsh test/service/Start-CacheVM.ps1
pwsh test/service/Stop-CacheVM.ps1
```

## The -WhatIf contract across the pairs

Every `Start-*VM.ps1` / `Stop-*VM.ps1` declares
`[CmdletBinding(SupportsShouldProcess)]` and checks the service operation
before imports, runtime writes, storage mounts or VM work. `-WhatIf`
reports that operation and returns without starting or stopping anything.
`Start-PoolControlVM -HostSideProof -WhatIf` uses the same early
return; an actual host-side proof retains its build and process-launch
confirmation gates.

## One start pipeline for the extension services

`Start-StashVM.ps1`, `Start-PoolControlVM.ps1` and
`Start-DownloadAgentVM.ps1` confirm the operation, name their service
and run [`Start-ExtensionService.ps1`](Start-ExtensionService.ps1), as the
three `Stop-*VM.ps1` scripts run `Stop-ExtensionService.ps1`. The shared
script runs every phase up to the VM build. Each service profile selects
the script that resolves the guest address and checks readiness.

| Service key | Script |
| --- | --- |
| `stash` | [Invoke-StashService.ps1](Invoke-StashService.ps1) |
| `pool-control` | [Invoke-PoolControlService.ps1](Invoke-PoolControlService.ps1) |
| `download-agent` | [Invoke-DownloadAgentService.ps1](Invoke-DownloadAgentService.ps1) |

The launcher runs the selected script in its own scope inside the start
operation's `try` block, so an `exit` there ends the start through the
`finally` that closes the operation. A step that parts run
alike is a script block in the shared script that a part dot-sources where it
runs it. The pool control service and download agent use shared steps to wait
for the guest address, recover it and report the deployed source. The stash
service handles its own address and source. All three services use a shared
step to decide the outcome. A part refuses
to run on its own. `Start-PoolControlVM.ps1 -HostSideProof` keeps its
host-side launch in its own script, and the caching proxy keeps its own start.
See the shared [lifecycle rationale](https://yuruna.link/42e220c4-0008).

## The readiness budget across the three VM bring-ups

The stash, download agent and pool control VM bring-ups wait through
`Wait-YurunaServiceVMDaemon`. `Get-ExtensionServiceReadyTimeoutSeconds`
resolves their shared 2700 s default and positive-integer environment
overrides; `Get-DownloadAgentServiceReadyTimeoutSeconds` delegates to it.
Their override names remain `YURUNA_STASH_SERVICE_READY_TIMEOUT_SECONDS`,
`YURUNA_DOWNLOAD_AGENT_SERVICE_READY_TIMEOUT_SECONDS` and
`YURUNA_POOL_CONTROL_SERVICE_READY_TIMEOUT_SECONDS`.

The wait extends up to twice its initial budget only while the guest
reports that cloud-init is still running. A marker becomes active after a
`Ready` or `Unreachable` verdict; `StillBuilding` and failure leave it
inactive. A daemon confirmed only from inside its guest is advertised
without an unverified URL. See the shared
[lifecycle rationale](https://yuruna.link/42e220c4-0008).

## The name/folder split

`config/template/*.config.yml.template` and the service roster in
[`../modules/Test.ServiceGuest.psm1`](../modules/Test.ServiceGuest.psm1) declare
only a script *name* (`stopScript: Stop-StashVM.ps1`); the harness
supplies this folder when it resolves one. That keeps the extension config
schema -- which pins the value to a bare filename -- unchanged for
third-party extensions, and keeps "where service scripts live" a single
decision rather than one repeated in every config.

The Stop name is derived from the Start name rather than listed
(`Get-PoolWorkerStopScriptName` in
[`../modules/Test.PoolWorker.psm1`](../modules/Test.PoolWorker.psm1)), so a
pair that stops matching by name stops being retirable during pool-worker
conversion. Keep both halves of a pair in this folder.

## Path base

Each script resolves its roots through
`Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder`,
which walks one level up to `test/`. Pre-prelude module imports use
`Join-Path $PSScriptRoot '../modules/<name>.psm1'`.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.14

Back to [Yuruna](../../README.md)
