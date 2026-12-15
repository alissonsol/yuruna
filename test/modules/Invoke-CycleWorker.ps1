<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42b78fbd-8036-4aa8-93eb-161e72bdba4a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner cycle
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Run exactly ONE cycle, then exit. Spawned fresh by Start-TestRunner.ps1.

.DESCRIPTION
    This is the volatile half of the runner. Everything that changes when the inner
    runner changes lives here or in the modules this script imports: the framework
    repo pull, the pool-configuration gate, the pre-spawn cleanup, the watchdog, the inner
    spawn itself, and the cycle-end hooks.

    It exists as a separate PROCESS so that an edit to it -- or to any module it
    imports -- is picked up by the very next cycle. The long-lived runner holds its
    own code resident and would otherwise keep running whatever it parsed at
    startup, so an update would need a runner restart to take effect.
    Start-TestRunner.ps1 keeps only what must not be redone per cycle: the
    single-instance pidfile, the startup recovery, the runner state machine, and
    the Ctrl+C subscription.

    The operator never invokes this directly.

    Transient outcomes (a failed pull, a paused pool, a drain request, a failed
    spawn) are reported through runner.cycle.outcome.json rather than an exit code,
    because the exit-code space belongs to the inner runner and a sentinel number
    could be mistaken for a real failure. The pause that follows a transient outcome
    is the caller's: a sleep here could not be interrupted by the Ctrl+C the
    operator pressed in the runner's own shell.

    The record is required of every cycle, not only the transient ones: the caller
    scores a pass only from a record that names its generation. When this process
    cannot record a clean cycle it exits with a non-zero code instead of 0, and a
    cycle that produced no result at all is recorded as a failure.

    A handoff reaches this process through the environment the runner
    sets around the spawn: a handoff token with YURUNA_HANDOFF_PREFLIGHT makes
    this a preflight cycle (validated here against the recorded runner, then
    passed to the inner), YURUNA_HANDOFF_BARRIER marks the first ordinary cycle
    after a handoff. A cycle held by the runner gate reports gate-held and
    changes nothing.

    Strict binding: an unknown or misspelled parameter is a binding error.

    See docs/runner-outer-loop.md for the loop contract and the state machine.

.PARAMETER Cycle
    Cycle number, for log correlation only. The counter itself lives in the caller.
.PARAMETER ConfigPath
    test.config.yml path. Defaults to the resolved canonical path.
.PARAMETER NoGitPull
    Skip the framework repo pull for this cycle.
.PARAMETER NoHostService
    Forwarded to the inner runner.
.PARAMETER SkipPreCycleConfigCheck
    Forwarded to the inner runner: skip this cycle's Test-RunnerConfig.ps1
    preflight. An operator who bypassed the outer's startup gate for an
    in-progress edit would otherwise be stopped by the same check one
    layer down, on the very run they asked to bypass it for.
.PARAMETER CycleDelaySeconds
    Forwarded to the inner runner.
.PARAMETER LogLevel
    Forwarded to the inner runner.
.PARAMETER CycleGeneration
    The runner-issued <runnerInstanceId>:<cycle> generation. Handed to the
    inner in YURUNA_CYCLE_GENERATION and echoed in the cycle outcome, so
    per-cycle evidence can be matched to the cycle that produced it.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '',
    Justification = '$global:__YurunaHostID is the cross-host pool-identity channel; set at script top so NDJSON events + status.json carry hostID for pool joins.')]
[CmdletBinding()]
param(
    [int]$Cycle = 1,
    [string]$ConfigPath = $null,
    [switch]$NoGitPull,
    [switch]$NoHostService,
    [switch]$SkipPreCycleConfigCheck,
    [int]$CycleDelaySeconds = 30,
    [ValidateSet('Error', 'Warning', 'Information', 'Verbose', 'Debug', IgnoreCase = $true)]
    [string]$LogLevel,
    [ValidatePattern('^[0-9a-f]{32}:[1-9][0-9]{0,8}$')]
    [string]$CycleGeneration
)

# --- REGION: Resolve paths
# Lives under test/modules/ alongside Invoke-InnerRunner.ps1: the outer
# runner is the only legitimate caller, so it stays out of test/'s operator-facing
# layer. $PSScriptRoot is therefore test/modules/, one level below $TestRoot.
Import-Module (Join-Path $PSScriptRoot '../../automation/Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Test.Prelude.psm1') -Global -Force
$paths      = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder -ConfigPath $ConfigPath
$TestRoot   = $paths.TestRoot
$RepoRoot   = $paths.RepoRoot
$ModulesDir = $paths.ModulesDir
$ConfigPath = $paths.ConfigPath
$env:YURUNA_CONFIG_PATH = Get-YurunaConfigPath -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -OverrideOnly

$InnerScript = Join-Path $ModulesDir 'Invoke-InnerRunner.ps1'
if (-not (Test-Path -LiteralPath $InnerScript)) {
    Write-Error (Format-YurunaOperatorMessage -Key 'exceptions.runner_187b34999bcb56f2' -Arguments @{ innerScript = "$InnerScript" })
    exit 1
}

# --- REGION: Re-import modules
# Fresh per cycle. -Force on every import is the point of this process: the
# modules are re-read from disk each cycle, so a fix lands without restarting
# the runner.
Initialize-YurunaEntryPointModuleSet -For Outer -ModulesDir $ModulesDir
# -LogLevel, else test.config.yml's logLevel, for this process and the watchdog
# job and workers it starts (published in YURUNA_LOG_LEVEL).
$cycleConfig = Get-YurunaConfigContent -ID test-config -Path $ConfigPath
$null = Resolve-LogLevel -CmdLineLevel $(if ($PSBoundParameters.ContainsKey('LogLevel')) { $LogLevel }) `
    -ConfigLevel $(if ($cycleConfig -is [System.Collections.IDictionary]) { [string]$cycleConfig['logLevel'] })
# Chaos tests only (Test.FaultInjection): a fault once the module set loaded.
if ($env:YURUNA_FAULT_POINTS) { Import-Module (Join-Path $PSScriptRoot 'Test.FaultInjection.psm1') -DisableNameChecking; Invoke-YurunaFaultPoint -Name 'cycle-import' }

# --- REGION: Bootstrap runtime + log dirs
# The runtime/log dirs are already published by the caller; re-resolving is
# idempotent and keeps this script runnable on its own for diagnosis.
$null = Initialize-YurunaRuntimeDir
$null = Initialize-YurunaLogDir
$global:__YurunaHostID = Get-YurunaHostID

# NOT done here, deliberately, because each is once-per-runner and re-running it
# per cycle is actively harmful: the single-instance pidfile dance (a child would
# classify its own parent as a competing runner and kill it), Invoke-RunnerRecovery
# (it clears control.step-pause / control.cycle-pause, so the operator's pause would
# be dropped at every cycle boundary), and Initialize-RunnerState (a fresh runID per
# cycle breaks run continuity on the event stream).

$pwshExe = Get-PwshExePath
# -NonInteractive: the inner shares this console and must refuse any prompt
# rather than park the host on one; it neutralizes its own prompts at startup,
# and the flag closes the window before that.
$argList = New-InnerRunnerArgumentList -ScriptPath $InnerScript -Parameters $PSBoundParameters `
    -ExcludeParameter @('Cycle', 'CycleGeneration') -NonInteractive

# --- REGION: Ctrl+C handler
# This process is not the one the operator's Ctrl+C reaches; the caller owns
# shutdown and kills this whole tree when it is requested. A local, never-set
# handle keeps the shared cycle code working unchanged.
$shutdownState = @{ Requested = $false; ExitAfterLabel = 'cycle' }

$forwardEnvSnapshot = @{}
foreach ($n in @('YURUNA_CACHING_PROXY_SERVICE_IP','YURUNA_RUNTIME_DIR','YURUNA_LOG_DIR',
                 'YURUNA_LOG_LEVEL','YURUNA_OCR_COMBINE','YURUNA_ROOT','YURUNA_CONFIG_PATH',
                 'YURUNA_STATUS_PUBLIC_URL')) {
    $v = [Environment]::GetEnvironmentVariable($n)
    if ($null -ne $v -and $v -ne '') { $forwardEnvSnapshot[$n] = $v }
}

# --- REGION: Handoff transport
# A preflight token is honored only after it validates for this process: its
# parent must be the recorded, live runner. An invalid one is not an ordinary
# cycle either -- the cycle reports gate-held and the runner re-decides.
$handoffTokenID = [string]$env:YURUNA_HANDOFF_TOKEN
$handoffPreflightRequested = ($env:YURUNA_HANDOFF_PREFLIGHT -eq '1') -and [bool]$handoffTokenID
$handoffPreflight = $null
if ($handoffPreflightRequested -and $handoffTokenID -match '^[0-9a-f]{32}$' -and
    (Get-Command Test-YurunaRunnerHandoffToken -ErrorAction SilentlyContinue)) {
    $checked = Test-YurunaRunnerHandoffToken -TokenID $handoffTokenID -Role cycle -RuntimeDir $env:YURUNA_RUNTIME_DIR
    if ($checked.Valid) { $handoffPreflight = $checked }
}
if (-not $handoffPreflight) {
    # The inner must never inherit a preflight request this process rejected.
    Remove-Item -LiteralPath 'Env:YURUNA_HANDOFF_TOKEN' -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath 'Env:YURUNA_HANDOFF_PREFLIGHT' -ErrorAction SilentlyContinue
}
$handoffBarrierRequestID = if ($env:YURUNA_HANDOFF_BARRIER) { [string]$env:YURUNA_HANDOFF_BARRIER } else { $null }

# --- REGION: Run one cycle
# See https://yuruna.link/4213a0b3-0013
$cycleState = @{
    RepoRoot                  = $RepoRoot
    ConfigPath                = $ConfigPath
    InnerScript               = $InnerScript
    PwshExe                   = $pwshExe
    ArgList                   = $argList
    ForwardEnvSnapshot        = $forwardEnvSnapshot
    ShutdownState             = $shutdownState
    NoGitPull                 = [bool]$NoGitPull
    TestRoot                  = $TestRoot
    CycleGeneration           = if ($CycleGeneration) { $CycleGeneration } else { $null }
    HandoffPreflightRequested = [bool]$handoffPreflightRequested
    HandoffPreflightTokenId   = if ($handoffPreflight) { $handoffTokenID } else { $null }
    HandoffPreflightPurpose   = if ($handoffPreflight) { [string]$handoffPreflight.Purpose } else { $null }
    HandoffPreflightRequestId = if ($handoffPreflight) { [string]$handoffPreflight.RequestID } else { $null }
    HandoffBarrierRequestId   = $handoffBarrierRequestID
}
# The same timing defaults the outer runner uses, from the one table: this
# process arms the step watchdog, so a copy of its own would be the one that
# counts while the resident's banner showed another.
$tunable = Get-RunnerTunableDefault
foreach ($key in $tunable.Keys) { $cycleState[$key] = $tunable[$key] }
Invoke-RunnerOuterCycle -Cycle $Cycle -State $cycleState
$result = Get-LastOuterCycleResult

# --- REGION: Write the cycle result
# Written before exiting so the caller can distinguish "the inner failed" from
# "the cycle never got that far". The caller scores a pass only from this
# record, so the publisher withholds a clean exit code when the record cannot be
# verified, and a cycle that produced no result at all is recorded as a failure.
$outcomeFile = Join-Path $env:YURUNA_RUNTIME_DIR 'runner.cycle.outcome.json'
$exitCode = Publish-CycleOutcomeRecord -Result $result -OutcomeFile $outcomeFile -CycleGeneration $CycleGeneration

exit $exitCode
