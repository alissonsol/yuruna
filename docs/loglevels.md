<a id="42162449-0001"></a>

# Log-level cascade

Every Yuruna entry point shares one resolved log level that gates which
PowerShell streams reach the terminal AND propagates to every child
pwsh / per-cycle inner runner / sequence engine through `$env:YURUNA_LOG_LEVEL`.

The canonical implementation lives in
[`framework/runner/modules/Test.LogLevel.psm1`](../framework/runner/modules/Test.LogLevel.psm1).
This module is the single source of truth for the rank table +
preference cascade, so it is not duplicated across the 60+ scripts and
runner files that depend on it.

**This cascade is a different concern from "which module do I call to log
something."** Three modules own disjoint logging jobs and a contributor
picking the wrong one introduces silent shadowing: `Yuruna.Log.psm1`
(shadows the standard `Write-*` cmdlets so console output is also teed into
the cycle HTML), `Test.Log.psm1` (owns the cycle folder, NDJSON events, and
`manifest.json`), and `Test.Output.psm1` (a reusable PASS/FAIL/WARN tally and
`Write-Summary` banner for one-shot check scripts, so `Test-RunnerConfig.ps1` and
similar scripts do not each reimplement the counters). See
[framework/runner/modules/README.md -- Three loggers, three jobs](../framework/runner/modules/README.md#three-loggers-three-jobs)
for the full decision tree and the drift scenarios it prevents.

<a id="42162449-0002"></a>

## Levels

| Rank | Level         | Why a level exists |
|------|---------------|--------------------|
| 1    | `Error`       | Highest priority. Always visible. |
| 2    | `Warning`     | Operator-actionable problems that did NOT fail the cycle. |
| 3    | `Information` | Default. Step-level progress, banners, PASS/WARN/FAIL rows. |
| 4    | `Verbose`     | What each OCR engine reads on every `waitForText` poll -- the operator-relevant signal when a step is hanging -- plus child-process command lines. |
| 5    | `Debug`       | Wire-protocol traces (VNC bytes, scancode bursts). |

Each level shows itself **and every higher-priority level**. `-LogLevel
Warning` shows Error + Warning; `-LogLevel Verbose` shows everything
except Debug.

<a id="42162449-0003"></a>

## Three-state resolution

1. **Command-line override** -- `-LogLevel Verbose` on
   `Start-TestRunner.ps1` / `Invoke-InnerRunner.ps1` /
   `Debug-TestSequence.ps1` / `install/Invoke-YurunaSetup.ps1`.
2. **`logLevel:` in `test.config.yml`** -- hot-reloadable; the inner
   runner re-resolves on every `Sync-RunnerStepConfig`, so an operator can
   edit the YAML mid-cycle and the next step picks it up.
3. **Default `Information`** -- invalid values fall back here with a
   one-line warning, so a YAML typo does not silently silence the
   transcript.

The default differs by entry point. The three-phase scripts
(`Deploy-Resource.ps1` / `Publish-Component.ps1` / `Deploy-Workload.ps1`),
`Test-DeploymentConfig.ps1` and `Remove-DeploymentResource.ps1` default to `Error` --
they run interactively, where anything above an error is noise.
Only the test runner (`Start-TestRunner.ps1`) and `install/Invoke-YurunaSetup.ps1`
default to `Information`: their transcripts are the record of a long
run nobody watched all of.

The cmdline override wins over a hot-reload: start a runner at
`Information` and a config edit to `Warning` will not promote it. Stop
the runner and restart without `-LogLevel` to release the override.

<a id="42162449-0004"></a>

## Propagation across pwsh boundaries

Child pwsh processes (the outer -> inner spawn, sequence engine
subprocesses, `Debug-TestSequence` standalone) inherit `$env:YURUNA_LOG_LEVEL`
but NOT PowerShell preference variables. The outer runner and the
cycle worker resolve the level themselves (`-LogLevel`, else the
config's `logLevel`) before they start anything, so the watchdog job, the
pool notifier and the runner's workers (`Invoke-CycleRequestWorker`,
`Invoke-HostDiagnosticWorker`, `Invoke-PoolStorageReplication`,
`Send-CycleEventBatch`, `Start-HostAddressBeacon`,
`Invoke-RecoveryProbe`, `Invoke-GuestDiagnosticWorker`) inherit it. The env var IS the propagation
channel. The cascade module exports `Use-LogLevelFromEnv`; every child
script that should honor the parent's level calls it at the top:

```
# Honor logLevel from Start-TestRunner.ps1 via $env:YURUNA_LOG_LEVEL. See docs/loglevels.md.
$_logLevelMod = Join-Path $PSScriptRoot '../../../runner/modules/Test.LogLevel.psm1'
if (-not (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) -and (Test-Path $_logLevelMod)) {
    Import-Module $_logLevelMod -Global
}
if (Get-Command Use-LogLevelFromEnv -ErrorAction SilentlyContinue) { Use-LogLevelFromEnv }
```

This idiom keeps each
`framework/host/<platform>/guest.<x>/{Save-YurunaVMImage,New-YurunaVM}.ps1` from carrying an
11-line copy-paste rank table.

**Load only when absent, never `-Force`.** Some of these scripts are
run IN-PROCESS by their caller (`Start-CacheVM.ps1`
calls `Initialize-GuestImage.ps1` with the call operator), and a
forced re-import there tears down and rebuilds the module instance the
caller is already using -- taking whatever that instance keeps in module
scope with it, and narrating a dozen import lines into the transcript at
Verbose. The tradeoff is
that an edit to the module mid-session is not picked up, which is
acceptable for a leaf script that only reads the level. The two values
that must outlive such a re-import -- the child transcript's path/owner
pid and the caller's captured `ProgressPreference` -- are anchored in the
runspace `$global:` scope rather than in module scope for the same
reason.

<a id="42162449-0005"></a>

### A setup run is the deepest chain of it

`install/Invoke-YurunaSetup.ps1` resolves the level, then starts a dozen repo scripts,
each in its own pwsh, and some of those start the per-guest builders:

```
Invoke-YurunaSetup.ps1 -LogLevel Debug
  +- operate/service/Start-CacheVM.ps1        Use-LogLevelFromEnv
       +- framework/host/<platform>/guest.<x>/New-GuestVM.ps1   Use-LogLevelFromEnv
```

Nothing is passed on the command line down that chain -- the environment
variable is inherited at each hop, so every script that calls
`Use-LogLevelFromEnv` lands on the level the operator asked for. The one
hop it does NOT survive is the Windows elevated relaunch: `-Verb RunAs`
builds the process through the AppInfo service, which does not carry the
parent's environment, so `Invoke-YurunaSetup.ps1` passes the resolved level to its own
elevated copy as an argument. `Test.SetupLogLevel.Tests.ps1` guards both
halves.

A script started this way applies the level AFTER its own preference
assignments, and where it also assigns `$InformationPreference` at
script scope it re-reads that variable from the global the cascade
writes. A script-scoped assignment shadows the global for the rest of
the file, so without the re-read `-LogLevel Error` would quiet every
child but not the lines of the script that set it.

Service VM builders relay routine detail through Verbose, including when
output is redirected or the console has color disabled. An interactive
console shows the elapsed time and current step on one line that clears
when the builder finishes. Warnings and errors appear as they arrive. If
the build fails, the start also prints up to 400 of the most recent hidden
lines to give context for the failure.

<a id="42162449-0006"></a>

## Why `$ErrorActionPreference` stays at `Continue`

`Set-LogLevelPreference` writes `$global:WarningPreference`,
`$global:InformationPreference`, `$global:VerbosePreference`,
`$global:DebugPreference`, and (at Verbose+) `$global:ProgressPreference`.
It deliberately does NOT touch `$ErrorActionPreference`. Errors must
stay visible at every level, and PowerShell's `-ErrorAction Stop`
semantics depend on the inherited default -- silencing the preference
would suppress the throw-on-error contract that many `try/catch`
blocks rely on.

<a id="42162449-0007"></a>

## Why `ProgressPreference` collapses at Verbose+

`Write-Progress` overwrites the bottom line of the terminal. At Verbose
or Debug the per-poll OCR text would scroll past and the progress bar
would replay each tick, making the transcript unreadable. The cascade
silences it past Information so `-LogLevel Verbose` gives clean,
line-oriented output.

<a id="42162449-0008"></a>

## Progress regions are separate from the level

`Write-Progress` paints a repainting region that no log level suppresses and no
screen reader can follow. Silence it independently:

```powershell
$ProgressPreference = 'SilentlyContinue'
```

Nothing is lost -- progress regions carry no information the transcript does not
already hold. See [accessibility.md](accessibility.md).

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna](../README.md)
