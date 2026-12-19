<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422de2af-9e3f-4bca-8c35-df0040af74c0
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    Dev helper: run one test sequence (with its dependency chain) from a
    chosen step. No image download; reuses an existing VM if present.
    See docs/test-sequences.md for usage and naming.

    When the named sequence declares a `guestPrerequisites:` chain (the same chain
    the cycle planner walks), Debug-TestSequence runs every prereq sequence
    in order BEFORE the named sequence -- start.* + workload.* both, in
    dependency order -- so the VM lands in the same state the runner
    would have produced. -StartStep/-StopStep index into the resulting
    CONCATENATED step list across the whole chain.

    A name and a path both select
    the full chain. A path specifies the top-level file directly. Use a path for a
    separate project checkout outside <RepoRoot>/data/work/project/.

.PARAMETER SequenceName
    Base name (no .yml, e.g. "workload.guest.ubuntu.server.24")
    OR a path to an existing .yml sequence file. The path
    form is shell-tab-completion friendly; it supplies the
    top-level file directly while the dependency chain is
    still walked via the standard search paths. GuestKey
    is derived from the basename. Required.
.PARAMETER StartStep
    1-based start step in the CONCATENATED chain. Default 1.
.PARAMETER StopStep
    1-based stop (inclusive) in the CONCATENATED chain.
    VM left running after.
.PARAMETER ConfigPath
    Default: the file YURUNA_CONFIG_PATH names, else config/current/test.config.yml.
.PARAMETER VMName
    Override the VM name (default: derived from guest key).
.PARAMETER GuestKey
    Override guest-folder lookup. Default: walk dotted
    prefixes of the name after the first dot, longest
    first, and pick the first one with a
    framework/host/<short>/<guestKey>/ folder. Needed when a
    cascade-child sequence (e.g.
    workload.guest.ubuntu.server.24.k8s.text-to-sql.baseline)
    must reuse a shorter guest's scripts but the walk
    would pick the wrong base.
.PARAMETER ShowSensitive
    Print expanded passwords / vault secrets in the
    transcript. OFF by default to match production
    (Start-TestRunner). Turn on only for one-off
    local debugging; never share a transcript captured
    with this switch on.
.PARAMETER SkipPreCycleConfigCheck
    Skip the pre-cycle Test-RunnerConfig.ps1 preflight.
    Default: gate runs (matches Start-TestRunner). Use
    for in-progress edits where you want to iterate on
    a sequence while test.config.yml / vault.yml /
    users.yml are still being adjusted.
.PARAMETER LogLevel
    Error|Warning|Information|Verbose|Debug. Each level shows itself + all higher-priority streams (Error highest). Omit to read test.config.yml.logLevel (default "Information").
#>

param(
    [Parameter(Mandatory=$true)]
    [string]$SequenceName,

    [int]$StartStep = 1,

    [int]$StopStep = 0,

    [string]$ConfigPath = $null,

    [string]$VMName = $null,

    [string]$GuestKey = $null,

    [switch]$ShowSensitive,

    [switch]$SkipPreCycleConfigCheck,

    # Skip the built-in HTTP host service, matching Start-TestRunner /
    # Invoke-InnerRunner. Without it, an enabled hostService is started
    # (restarted) so the dashboard tracks this run.
    [switch]$NoHostService,

    # Skip refreshing <RepoRoot>/project. An orchestration caller clones the project
    # ONCE before iterating its inner sequences, then passes this so each child
    # Debug-TestSequence reuses that fresh tree instead of re-cloning per entry.
    # Standalone callers should omit it -- the default clone keeps a lone
    # Debug-TestSequence run in sync with the runner (same as Invoke-InnerRunner).
    [switch]$NoProjectClone,

    # Three-state: omitted -> read from test.config.yml.logLevel;
    # explicit value -> override (wins over YAML). Single-pass resolution
    # below -- this script doesn't run a long-lived cycle loop.
    [ValidateSet('Error', 'Warning', 'Information', 'Verbose', 'Debug', IgnoreCase = $true)]
    [string]$LogLevel
)

# A Windows console code page prints Chinese and Hebrew catalog text as
# question marks; YURUNA_KEEP_CONSOLE_ENCODING=1 keeps the console's own.
if ($IsWindows -and $env:YURUNA_KEEP_CONSOLE_ENCODING -ne '1') { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) }

Import-Module (Join-Path $PSScriptRoot '../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking

# Cmdline override for three-state resolution further down (after config
# load). PSBoundParameters is the only reliable source -- `[string]` defaults
# to '' when omitted.
$script:CmdLineLogLevel = if ($PSBoundParameters.ContainsKey('LogLevel')) { $LogLevel } else { $null }

# --- REGION: Resolve paths
Import-Module (Join-Path $PSScriptRoot "../framework/runner/modules/Test.Prelude.psm1") -Global -Force
$paths        = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -ConfigPath $ConfigPath
$TestRoot     = $paths.TestRoot
$RepoRoot     = $paths.RepoRoot
$ModulesDir   = $paths.ModulesDir
$SequencesDir = $paths.SequencesDir
$ConfigPath   = $paths.ConfigPath
# Publish an operator-selected file for cross-module configuration reloads.
$env:YURUNA_CONFIG_PATH = Get-YurunaConfigPath -ID test-config -Path $ConfigPath -RepoRoot $RepoRoot -OverrideOnly

# Canonical exit codes (centralized in Test.Prelude so a future change
# to the contract -- e.g. introduce code 2 for "needs operator action" --
# lands in one place rather than touching ~15 bare `exit 1` sites here.)
$ExitOk      = Get-EntryPointExitCode -Outcome Ok
$ExitFailure = Get-EntryPointExitCode -Outcome Failure

# The steps this run took, in order, for the typed result recorded at every exit.
$script:RecoverySteps = [System.Collections.Generic.List[object]]::new()
# --- REGION: Save-SequenceRecoveryResult
function Save-SequenceRecoveryResult {
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][int]$ExitCode)
    # A nested run is a step of its owner's cycle; the owner records the result.
    if ($isNested -or -not (Get-Command Save-RecoveryResult -ErrorAction SilentlyContinue)) { return }
    $null = Save-RecoveryResult -EntryPoint sequence -ExitCode $ExitCode -Steps @($script:RecoverySteps)
}

# --- REGION: Canonical module set for the Sequence entry-point
# See https://yuruna.link/42010605-0019
$savedVerbose = $global:VerbosePreference
$global:VerbosePreference = "SilentlyContinue"
Initialize-YurunaEntryPointModuleSet -For Sequence -ModulesDir $ModulesDir
# Import the Yuruna.Log proxy separately. It is in framework/automation/, outside
# the module set in framework/runner/modules/.
$yurunaLogModule = Join-Path -Path $RepoRoot -ChildPath "framework/automation" -AdditionalChildPath "Yuruna.Log.psm1"
if (Test-Path $yurunaLogModule) {
    Import-Module $yurunaLogModule -Global -Force
}
# Test.SequenceRunner.psm1 holds this script's chain-planning +
# chain-execution logic so it can be unit-tested with fixture data
# (see framework/runner/modules/Test.SequenceRunner.psm1 header).
Import-Module (Join-Path $ModulesDir 'Test.SequenceRunner.psm1') -Global -Force
# Test.Orchestrator runs an orchestration sequence (InvokeTestSequence steps,
# no guest prerequisites) in-process under one status cycle. Detected + dispatched below,
# before the guest path.
Import-Module (Join-Path $ModulesDir 'Test.Orchestrator.psm1') -Global -Force
$global:VerbosePreference = $savedVerbose

# --- REGION: Nested-cycle detection
# See https://yuruna.link/42010605-0018
$cycleCtx = Get-CycleContext
$isNested = [bool]$cycleCtx
if ($isNested) {
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_2ec80e33b40cafb3' -Arguments @{ cycleStartTimeUtc = "$($cycleCtx.cycleStartTimeUtc)"; parentId = "$($cycleCtx.parentId)" })
}

# --- REGION: Log level
# Precedence: command line, then test.config.yml, then 'Information'.
# See https://yuruna.link/42162449-0003
# Reset + repopulate the sequence-action / host-I/O registries so a
# stale extension registered earlier in the same shell cannot shadow
# a renamed verb today. Rationale + ordering live in Test.Prelude.
Initialize-SequenceEngineRegistry -ModulesDir $ModulesDir -Confirm:$false
$cfgForLevel = Get-YurunaConfigContent -ID test-config -Path $ConfigPath
$configLevel = Get-TestConfigValue -Config $cfgForLevel -Path 'logLevel'
$null = Test.LogLevel\Resolve-LogLevel -CmdLineLevel $script:CmdLineLogLevel -ConfigLevel $configLevel

# Auto-relaunch under sg libvirt on host.ubuntu.kvm when this shell's
# group set lacks libvirt -- Debug-TestSequence runs the engine which
# calls virsh / virt-install on demand. No-op on other hosts / fresh
# shells.
Invoke-LibvirtGroupReExecIfNeeded -HostPlatform (Get-HostPlatform) -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters

# --- REGION: Completion record for a waiting parent
# A parent that waits for this run (the replay of a workload session) names a
# completion record and an invocation id; the outer finally writes the record.
# The names are read once and removed, so no process this run starts inherits
# them.
$completionSidecar    = [string]$env:YURUNA_SEQUENCE_COMPLETION_SIDECAR
$completionInvocation = [string]$env:YURUNA_SEQUENCE_INVOCATION_ID
Remove-Item -LiteralPath Env:\YURUNA_SEQUENCE_COMPLETION_SIDECAR,
    Env:\YURUNA_SEQUENCE_INVOCATION_ID -ErrorAction SilentlyContinue

# --- REGION: Elevation check
# See https://yuruna.link/42010605-0017
if (-not (Assert-Elevation -HostPlatform (Get-HostPlatform))) { exit $ExitFailure }

# --- REGION: Read config
$Config = Get-YurunaConfigContent -ID test-config -Path $ConfigPath
if (-not $Config) { Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_f62563beddeea65d' -Arguments @{ configPath = "$ConfigPath" }); exit $ExitFailure }

# --- REGION: Pre-cycle configuration check
# See https://yuruna.link/42010605-0016
$gateSkip   = [bool]($SkipPreCycleConfigCheck -or $isNested)
$gateReason = if ($SkipPreCycleConfigCheck) { '-SkipPreCycleConfigCheck' } else { "nested run -- the owner cycle already gated $ConfigPath" }
$gate = Invoke-PreCycleConfigCheck -TestRoot $TestRoot -ConfigPath $ConfigPath -Skip:$gateSkip -SkipReason $gateReason -CallerName 'Debug-TestSequence'
if (-not $gate.passed) { exit $gate.exitCode }

# --- REGION: Claim the runtime
# A non-nested run takes the one-shot lease and checks for another runner
# before its first side effect: the checkout refresh below replaces
# <RepoRoot>/project and the host service is restarted, both of which a
# live cycle depends on. Nested runs skip it: the owner cycle claimed the
# runtime and already passed this check. Every exit below passes through
# the finally block at the end of the script, which releases the lease.
# See https://yuruna.link/42010605-0013
if (-not $isNested -and -not (Initialize-YurunaOneShotEntryPoint -CallerName 'Debug-TestSequence')) {
    exit $ExitFailure
}
try {
    # --- REGION: Refresh <RepoRoot>/project from test.config.yml's repositories.projectUrl
    # Mirror Invoke-InnerRunner: the cycle's planner (and Resolve-SequencePath
    # right below) reads project-tree sequences from <RepoRoot>/data/work/project/, so an
    # absent or stale clone makes Debug-TestSequence silently diverge from the runner.
    # Skipped when repositories.projectUrl is empty (in-tree project layout).
    # Failure aborts before VM bring-up, same as the runner.
    $projUrl = $null
    if ($Config -is [System.Collections.IDictionary] -and
        $Config.repositories -is [System.Collections.IDictionary] -and
        $Config.repositories.Contains('projectUrl')) {
        $projUrl = [string]$Config.repositories.projectUrl
    }
    if ($NoProjectClone) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9d3a2ae3fb5cec6d')
    } else {
        $checkoutStep = Invoke-CycleCheckoutStep -RepoRoot $RepoRoot -ProjectUrl $projUrl
        [void]$script:RecoverySteps.Add($checkoutStep)
        $cloneRes = @{ success = $checkoutStep.Ok; skipped = $checkoutStep.Skipped; errorMessage = $checkoutStep.ErrorMessage }
        if (-not $cloneRes.success) {
            Write-Warning ""
            Write-Warning "========"
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_62763311ebf835f2' -Arguments @{ errorMessage = "$($cloneRes.errorMessage)" })
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_30850c083e8c60e9')
            Write-Warning "  <RepoRoot>/data/work/project/. Fix repositories.projectUrl in"
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_a8bdd8fe43f4954f')
            Write-Warning "========"
            Save-SequenceRecoveryResult -ExitCode $ExitFailure
            exit $ExitFailure
        }
    }

    # --- REGION: Start the host service
    # Shared gate (Test.Prelude) so enabled / -NoHostService / port / restart match the
    # inner runner. -Restart: a re-invoked Debug-TestSequence must pick up edits.
    # Skipped when nested: the owner already started (and owns) the host service;
    # a nested child restarting it would bounce the owner's live server mid-cycle.
    if (-not $isNested) {
        $startScript = Join-Path $RepoRoot 'operate/service/Start-HostService.ps1'
        $null = Start-YurunaHostServiceIfEnabled -Config $Config -StartScript $startScript -NoHostService:$NoHostService -Restart
    }
    # The configuration service is a caching-proxy-service companion (owned by Start-CacheVM.ps1),
    # not a test-entry-point concern, so it is intentionally not started here.

    # --- REGION: Detect host platform
    # HostPlatform is resolved BEFORE sequence resolution so Resolve-SequencePath can
    # prefer a per-host sequence variant (e.g. <Name>.macos.utm.yml) over the
    # generic <Name>.yml -- needed because a host can drive the same guest's
    # install differently (UTM's Ubuntu install powers off instead of rebooting).
    $HostPlatform = Get-HostPlatform
    if (-not $HostPlatform) { exit $ExitFailure }
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_82bcd42076e94095' -Arguments @{ hostPlatform = "$HostPlatform" })

    # --- REGION: Resolve sequence file
    # See https://yuruna.link/42010605-0015
    $SequencePathOverride = $null
    try {
        $resolved = Resolve-Path -LiteralPath $SequenceName -ErrorAction Stop
        if ($resolved -and (Test-Path -LiteralPath $resolved.Path -PathType Leaf) -and
            ($resolved.Path -like '*.yml' -or $resolved.Path -like '*.yaml')) {
            $SequencePathOverride = $resolved.Path
            $SequenceName = [System.IO.Path]::GetFileNameWithoutExtension($SequencePathOverride)
        }
    } catch { $null = $_ }

    # See https://yuruna.link/42010605-0014
    if (-not $SequencePathOverride -and $SequenceName -match '\.ya?ml$') {
        $SequenceName = $SequenceName -replace '\.ya?ml$', ''
    }

    if ($SequencePathOverride) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_8bd4b02d5e70403a' -Arguments @{ sequencePathOverride = "$SequencePathOverride"; sequenceName = "$SequenceName" })
        # Heads-up: if a host-variant sibling exists, Resolve-SequencePath
        # would have picked it (the runner does). Path-override skips that
        # tier, so warn loudly -- otherwise the operator thinks Debug-TestSequence
        # validated what the runner will execute, when it didn't.
        $hostShort = $HostPlatform -replace '^host\.',''
        if ($SequenceName -notmatch "\.$([regex]::Escape($hostShort))$") {
            $overrideDir  = Split-Path -Parent $SequencePathOverride
            $overrideExt  = [System.IO.Path]::GetExtension($SequencePathOverride)
            $variantPath  = Join-Path $overrideDir "$SequenceName.$hostShort$overrideExt"
            if (Test-Path -LiteralPath $variantPath) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9c7e07aeec1e2470' -Arguments @{ variantPath = "$variantPath" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_760f2248c0947561' -Arguments @{ hostPlatform = "$HostPlatform" })
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9d268a451a73a838')
            }
        }
        $SequencePath = $SequencePathOverride
    } else {
        $SequencePath = Resolve-SequencePath -SequencesDir $SequencesDir -Name $SequenceName -HostPlatform $HostPlatform -RepoRoot $RepoRoot
    }
    if (-not $SequencePath) {
        # Resolve-SequencePath returns $null on miss; Get-SequenceSearchPath
        # enumerates the same tier order so the operator sees the exact set of
        # candidates that were checked, rather than a fake "resolved path".
        $searched = Get-SequenceSearchPath -SequencesDir $SequencesDir -Name $SequenceName -HostPlatform $HostPlatform -RepoRoot $RepoRoot
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_c8257004f436177e' -Arguments @{ sequenceName = "$SequenceName" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_b5abb8162943db18')
        foreach ($p in $searched) { Write-Output "  $p" }
        Write-Output ""
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_b32c788449b89f51')
        $allDirs = @($SequencesDir) + (Get-ProjectFlatTestSearchDir -RepoRoot $RepoRoot)
        $allDirs |
            ForEach-Object { Get-ChildItem -Path $_ -Filter "*.yml" -ErrorAction SilentlyContinue } |
            Where-Object { $_.Name -notin @('actions.yml', '_snippets.yml', '_phrases.yml') } |
            Sort-Object BaseName -Unique |
            ForEach-Object { Write-Output "    $($_.BaseName)" }
        exit $ExitFailure
    }

    # Wire the host driver so contract calls (New-YurunaVM, Start-YurunaVM, Get-VMState, ...)
    # resolve without HostPlatform branches.
    [void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)

    if (-not (Assert-HostConditionSet -HostPlatform $HostPlatform)) { exit $ExitFailure }

    # --- REGION: Bootstrap runtime + log dirs
    # Test.YurunaDirectory / Test.OcrEngine / Test.Tesseract were
    # imported by Initialize-YurunaEntryPointModuleSet above.
    $null = Initialize-YurunaRuntimeDir
    $null = Initialize-YurunaLogDir
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d0c93f4c1ef556a0' -Arguments @{ directory = "$env:YURUNA_RUNTIME_DIR" })
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_d86eb14c32191314' -Arguments @{ directory = "$env:YURUNA_LOG_DIR" })

    # --- REGION: Ctrl+C handler
    # See https://yuruna.link/42010605-0012
    $script:CancelState = Register-EntryPointCancelHandler

    # See https://yuruna.link/42010605-0011
    if (-not $isNested -and (Get-Command Clear-StaleControlState -ErrorAction SilentlyContinue)) {
        $ctl = Clear-StaleControlState -Scope Startup -RuntimeDir $env:YURUNA_RUNTIME_DIR -Confirm:$false
        if ($ctl.cycleRestartCleared) { Write-Verbose "Cleared stale control.cycle-restart flag." }
        foreach ($w in $ctl.warnings) { Write-Verbose "Stale control-state sweep: $w" }
    }

    $activeEngines = Get-EnabledOcrProvider
    $combineMode = ($env:YURUNA_OCR_COMBINE -eq 'And') ? 'And' : 'Or'
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_37b6754fe040268f' -Arguments @{ join = "$($activeEngines -join ', ')"; combineMode = "$combineMode" })
    if (-not (Assert-TesseractInstalled)) { exit $ExitFailure }

    # --- REGION: Orchestration sequence dispatch (InvokeTestSequence steps)
    # See https://yuruna.link/42010605-0010
    $topLevelDoc = $null
    try { $topLevelDoc = Read-SequenceFile -Path $SequencePath } catch {
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_0eb9acf2273e09fd' -Arguments @{ sequencePath = "$SequencePath"; message = "$($_.Exception.Message)" })
        exit $ExitFailure
    }
    if (Test-OrchestrationSequence -Sequence $topLevelDoc) {
        # See https://yuruna.link/42010605-000f
        $admissionStep = Invoke-CycleAdmissionStep -HostPlatform $HostPlatform
        [void]$script:RecoverySteps.Add($admissionStep)
        if (-not $admissionStep.Ok) {
            Save-SequenceRecoveryResult -ExitCode $admissionStep.ExitCode
            exit $admissionStep.ExitCode
        }
        $orchRc = Invoke-OrchestrationSequence `
            -Sequence $topLevelDoc -SequencePath $SequencePath `
            -RepoRoot $RepoRoot -SequencesDir $SequencesDir -TestRoot $TestRoot `
            -HostPlatform $HostPlatform -Config $Config -ShowSensitive:$ShowSensitive
        Unregister-EntryPointCancelHandler
        $orchExit = ($orchRc -eq 0 ? $ExitOk : $ExitFailure)
        Save-SequenceRecoveryResult -ExitCode $orchExit
        exit $orchExit
    }

    # --- REGION: Derive GuestKey from the guest prerequisites
    # See https://yuruna.link/42010605-000e
    if ($GuestKey) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_79690a75cc829126' -Arguments @{ guestKey = "$GuestKey" })
    } else {
        try {
            $topSeq = Read-SequenceFile -Path $SequencePath
        } catch {
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_0eb9acf2273e09fd' -Arguments @{ sequencePath = "$SequencePath"; message = "$($_.Exception.Message)" })
            exit $ExitFailure
        }
        $osKeys = @()
        if ($topSeq -is [System.Collections.IDictionary] -and
            $topSeq.guestPrerequisites -is [System.Collections.IDictionary] -and
            $topSeq.guestPrerequisites.Keys.Count -gt 0) {
            $osKeys = @($topSeq.guestPrerequisites.Keys)
        }
        if ($osKeys.Count -eq 0) {
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_a8ae8ccf83869008' -Arguments @{ sequenceName = "$SequenceName"; sequencePath = "$SequencePath" })
            exit $ExitFailure
        }
        $osKey = $osKeys[0]
        if ($osKeys.Count -gt 1) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_ad81569ced59ff6c' -Arguments @{ sequenceName = "$SequenceName"; join = "$($osKeys -join ', ')"; osKey = "$osKey" })
        }
        $GuestKey = "guest.$osKey"
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_3d35ece66aa84b79' -Arguments @{ guestKey = "$GuestKey" })
    }

    # Final safety net: even an explicit -GuestKey must point to a real folder.
    if (-not (Test-GuestFolder -RepoRoot $RepoRoot -HostPlatform $HostPlatform -GuestKey $GuestKey)) {
        $folder = Join-Path $RepoRoot (Join-Path (Get-HostDriverPath $HostPlatform) $GuestKey)
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_24819dc9d233e1da' -Arguments @{ guestKey = "$GuestKey"; hostPlatform = "$HostPlatform"; folder = "$folder" })
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_dfd80a749d4fee8f')
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_0a7402a9f9613d98')
        exit $ExitFailure
    }

    # --- REGION: Derive VM name
    if (-not $VMName) {
        $Prefix = $Config.vmStart.testVMNamePrefix ?? "test-"
        $VMName = Get-TestVMName -GuestKey $GuestKey -Prefix $Prefix
    }

    # --- REGION: Build chain plan
    # See https://yuruna.link/42010605-000d
    $osKey = $GuestKey -replace '^guest\.',''
    $plan = Resolve-TestSequencePlan `
        -RepoRoot $RepoRoot `
        -SequencesDir $SequencesDir `
        -HostPlatform $HostPlatform `
        -SequenceName $SequenceName `
        -OSKey $osKey `
        -SequencePathOverride $SequencePathOverride
    if ($plan.resolveFailed) { exit $ExitFailure }
    $ChainEntries       = $plan.chainEntries
    $ChainPlan          = $plan.chainPlan
    $effectiveUser      = $plan.effectiveUser
    $effectiveHost      = $plan.effectiveHost
    $effectiveMemory    = $plan.effectiveMemoryStartupBytes
    $effectiveCores     = $plan.effectiveCores
    $effectiveExposeVirt = $plan.effectiveExposeVirtualizationExtensions
    $ChainTotalSteps    = $plan.chainTotalSteps
    $requiredSnapshotID = $plan.requiredSnapshotId
    # Warm path targets the persisted snapshot VM by its recorded id. An
    # explicit -VMName is an operator instruction to run against a specific
    # VM, so it wins: overwriting it here would silently redirect the run to
    # a different VM than the one the operator named on the command line.
    if ($plan.warmPath -and -not $PSBoundParameters.ContainsKey('VMName')) { $VMName = $requiredSnapshotID }

    # --- REGION: Validate StartStep / StopStep against the chain's TOTAL step count
    # $ChainTotalSteps was computed by the chain-plan block above. With a
    # single-sequence chain (no guest prerequisites OR path-override) this is exactly
    # that sequence's own step count; with prereqs it covers the whole
    # concatenated execution.
    $totalSteps = $ChainTotalSteps

    if ($StartStep -lt 1 -or $StartStep -gt $totalSteps) {
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_c5e5437853bd6622' -Arguments @{ startStep = "$StartStep"; totalSteps = "$totalSteps" })
        exit $ExitFailure
    }

    if ($StopStep -ne 0) {
        if ($StopStep -lt $StartStep) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_9bd6bf003a0b8625' -Arguments @{ stopStep = "$StopStep"; startStep = "$StartStep" })
            exit $ExitFailure
        }
        if ($StopStep -gt $totalSteps) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_6a91c5c4b76cc8ff' -Arguments @{ stopStep = "$StopStep"; totalSteps = "$totalSteps" })
            $StopStep = $totalSteps
        }
    }

    $effectiveStop = $StopStep -ne 0 ? $StopStep : $totalSteps

    $stopLabel = $StopStep -ne 0 ? ", stopping after step $effectiveStop" : ""

    # --- REGION: Concurrent-VM admission
    # See https://yuruna.link/42010605-000c
    $admissionStep = Invoke-CycleAdmissionStep -HostPlatform $HostPlatform -ExceptVMName $VMName
    [void]$script:RecoverySteps.Add($admissionStep)
    if (-not $admissionStep.Ok) {
        Save-SequenceRecoveryResult -ExitCode $admissionStep.ExitCode
        exit $admissionStep.ExitCode
    }

    # --- REGION: SSH-user override
    # See https://yuruna.link/42010605-000b
    if (-not (Get-Command Set-GuestSshUserOverride -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $ModulesDir 'Test.Ssh.psm1') -Force -Global -ErrorAction SilentlyContinue
    }
    if (Get-Command Clear-GuestSshUserOverride -ErrorAction SilentlyContinue) {
        Clear-GuestSshUserOverride
    }
    if ($effectiveUser -and (Get-Command Set-GuestSshUserOverride -ErrorAction SilentlyContinue)) {
        Set-GuestSshUserOverride -GuestKey $GuestKey -Username $effectiveUser
    }

    # --- REGION: Resolve the caching proxy endpoint from config + env
    # See https://yuruna.link/42010605-000a
    $envCacheIP    = if ($env:YURUNA_CACHING_PROXY_SERVICE_IP) { $env:YURUNA_CACHING_PROXY_SERVICE_IP.Trim() } else { '' }
    $configCacheIP = ''
    if ($Config.vmStart -is [System.Collections.IDictionary] -and $Config.vmStart.Contains('cachingProxyIPAddress')) {
        $configCacheIP = "$($Config.vmStart.cachingProxyIPAddress)".Trim()
    }
    $requiresCacheRegistry = Test-SequenceRequiresCacheRegistry -SequenceName @(
        @($ChainEntries | ForEach-Object { [string]$_.name }) + $SequenceName
    )
    $cacheEndpoint = $null
    if (($envCacheIP -or $configCacheIP) -and (Get-Command Resolve-CachingProxyEndpoint -ErrorAction SilentlyContinue)) {
        $endpoint = Resolve-CachingProxyEndpoint -EnvIP $envCacheIP -ConfigIP $configCacheIP
        $cacheEndpoint = $endpoint
        foreach ($line in $endpoint.Lines) { Write-Output $line }
        # Committing to this address for the guests below -- confirm it stays up
        # rather than trusting the single accept the probe saw. See the same call in
        # Test.Orchestrator: a cache rebuilt just before the run restarts squid once
        # while provisioning finishes, well after its ports first open.
        if ($endpoint.EffectiveIP -and (Get-Command Wait-CachingProxyServiceSettled -ErrorAction SilentlyContinue)) {
            $settle = Wait-CachingProxyServiceSettled -CacheIP $endpoint.EffectiveIP -Port $endpoint.HttpPort
            foreach ($line in $settle.Lines) { Write-Output $line }
        }
        $env:YURUNA_CACHING_PROXY_SERVICE_IP = $endpoint.EffectiveIP
    }

    # --- REGION: Resolve caching proxy URL
    # See https://yuruna.link/42010605-0309
    $cachingProxyUrl = Resolve-CachingProxyUrl
    $newVMProxy = if ($cachingProxyUrl) { $cachingProxyUrl } else { "" }
    if ($newVMProxy) {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_00d3aca89d9237fa' -Arguments @{ newVmProxy = "$newVMProxy" })
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_5b5842bc02378c5f')
    }

    # --- REGION: Ensure VM exists (reuse or create)
    if ((Get-VMState -VMName $VMName) -ne 'absent') {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_a1b32a2ad4857b3d' -Arguments @{ vmName = "$VMName" })
        # See https://yuruna.link/42010605-0308
        if ((Get-Command Get-VMNetworkAdapter -ErrorAction SilentlyContinue) -and
            (Get-Command Test-YurunaExternalSwitchUplink -ErrorAction SilentlyContinue)) {
            $reuseSwitchName = ''
            $reuseVerdict    = 'unknown'
            try {
                $reuseAdapter = Get-VMNetworkAdapter -VMName $VMName -ErrorAction Stop | Select-Object -First 1
                if ($reuseAdapter) { $reuseSwitchName = [string]$reuseAdapter.SwitchName }
                if ($reuseSwitchName) {
                    $reuseVerdict = [string](Test-YurunaExternalSwitchUplink -SwitchName $reuseSwitchName)
                }
            } catch {
                # Fail open: anything unevaluable stays 'unknown'. A probe that
                # could not run must never be reported as a fault.
                Write-Verbose "VM '$VMName': switch attachment not evaluable: $($_.Exception.Message)"
            }
            if ($reuseVerdict -notin @('healthy', 'unknown')) {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_1eeace18e9071c6f' -Arguments @{ vmName = "$VMName"; reuseSwitchName = "$reuseSwitchName"; reuseVerdict = "$reuseVerdict" })
            } else {
                Write-Verbose "VM '$VMName': switch '$reuseSwitchName' uplink verdict '$reuseVerdict'."
            }
        }
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_ad8be36c987288c8' -Arguments @{ vmName = "$VMName" })
        # See https://yuruna.link/42010605-0307
        $newVMArguments = @{ GuestKey = $GuestKey; RepoRoot = $RepoRoot; VMName = $VMName; CachingProxyUrl = $newVMProxy }
        if ($effectiveUser) {
            Write-Verbose "Forwarding -Username '$effectiveUser' from $($SequenceName).variables.username."
            $newVMArguments.Username = $effectiveUser
        }
        if ($effectiveHost) {
            Write-Verbose "Forwarding -Hostname '$effectiveHost' from $($SequenceName).variables.hostname."
            $newVMArguments.Hostname = $effectiveHost
        }
        # VM sizing overrides (variables.memoryStartupBytes / variables.cores) under
        # the same declare-or-drop rule as -Username: forwarded only when the target
        # New-GuestVM.ps1 declares them, else surfaced on Verbose by Invoke-GuestVMBuilder.
        if ($effectiveMemory) {
            Write-Verbose "Forwarding -MemoryStartupBytes '$effectiveMemory' from $($SequenceName).variables.memoryStartupBytes."
            $newVMArguments.MemoryStartupBytes = $effectiveMemory
        }
        if ($effectiveCores) {
            Write-Verbose "Forwarding -Cores '$effectiveCores' from $($SequenceName).variables.cores."
            $newVMArguments.Cores = $effectiveCores
        }
        if ($effectiveExposeVirt) {
            Write-Verbose "Forwarding -ExposeVirtualizationExtensions '$effectiveExposeVirt' from $($SequenceName).variables.exposeVirtualizationExtensions."
            $newVMArguments.ExposeVirtualizationExtensions = $effectiveExposeVirt
        }
        if ($plan.macAddressKey) { $newVMArguments.MacAddressKey = $plan.macAddressKey }
        # A guest built under this name has new SSH host keys; forget the pinned one.
        if (Get-Command Reset-GuestHostKeyPin -ErrorAction SilentlyContinue) { Reset-GuestHostKeyPin -VMName $newVMArguments.VMName -Confirm:$false }
        $r = New-YurunaVM @newVMArguments -Confirm:$false
        if (-not $r.success) {
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_7fbc520be847a724' -Arguments @{ errorMessage = "$($r.errorMessage)" })
            exit $ExitFailure
        }
        Write-Output "VM '$VMName' created."
    }

    # --- REGION: Ensure VM is running
    # See https://yuruna.link/42010605-0306
    $VMStartTimeoutSeconds = $Config.vmStart.startTimeoutSeconds ? [int]$Config.vmStart.startTimeoutSeconds : 120
    $VMBootDelaySeconds    = $Config.vmStart.bootDelaySeconds    ? [int]$Config.vmStart.bootDelaySeconds    : 15

    # Get-FirstExecutedStepAction (Test.SequenceRunner.psm1) returns $null when StartStep
    # is past the end -- the StartStep range-check just below reports that; here it simply
    # means "start the VM".
    $firstStepAction = Get-FirstExecutedStepAction -ChainEntries $ChainEntries -StartStep $StartStep

    if ($firstStepAction -eq 'loadDiskSnapshot') {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_99f490076f106bd0' -Arguments @{ vmName = "$VMName" })
    } elseif ((Get-VMState -VMName $VMName) -eq 'running') {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e254f9313b9ad995' -Arguments @{ vmName = "$VMName" })
    } else {
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_44a010f47f51d941' -Arguments @{ vmName = "$VMName" })
        $r = Start-YurunaVM -VMName $VMName -Confirm:$false
        if (-not $r.success) {
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_99bf63cc22ad6315' -Arguments @{ errorMessage = "$($r.errorMessage)" })
            exit $ExitFailure
        }
        $ok = Wait-VMRunning -VMName $VMName `
            -TimeoutSeconds $VMStartTimeoutSeconds -BootDelaySeconds $VMBootDelaySeconds
        if (-not $ok) {
            Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_f6f4b9dbaaab8f2f' -Arguments @{ vmName = "$VMName"; vmStartTimeoutSeconds = "${VMStartTimeoutSeconds}" })
            exit $ExitFailure
        }
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_871b3d6f64f4b730' -Arguments @{ vmName = "$VMName" })
    }

    # --- REGION: Register this run as a cycle in status.json
    # See https://yuruna.link/42010605-0305
    $nestedNodeID = $null
    $StatusFile   = Join-Path $env:YURUNA_RUNTIME_DIR 'status.json'
    if ($isNested) {
        # --- REGION: NESTED: attach a node to the owner's ONE cycle; never reset/own it
        # Ownership lives in the outermost process; here we only author our own
        # node in `nested` and write our transcript under the owner's cycle folder.
        if ($cycleCtx.statusPath)      { $StatusFile = [string]$cycleCtx.statusPath }
        $parentID     = [string]$cycleCtx.parentId
        $nestedNodeID = if ($parentID) { "$parentID/$SequenceName" } else { $SequenceName }
        # Start this run's own transcript nested under the owner's cycle folder --
        # no new top-level cycle number, no folder rename (owner concerns).
        $nestedLog = Start-NestedLogFile -RootCycleFolder ([string]$cycleCtx.rootCycleFolder) `
            -NodeID $nestedNodeID -CycleStartTimeUtc ([string]$cycleCtx.cycleStartTimeUtc)
        $LogFile   = $nestedLog.LogFile
        # Attach the node (running) so its nested tile appears immediately, with a
        # deep-link (LogRel) to this transcript.
        Register-NestedRunNode -StatusPath $StatusFile -NodeID $nestedNodeID -ParentID $parentID `
            -Name $SequenceName -Kind 'guest' -LogRel $nestedLog.LogRel -CycleStartTimeUtc ([string]$cycleCtx.cycleStartTimeUtc)
        # Propagate context one level deeper so anything THIS run itself spawns
        # attaches UNDER our node -- the same mechanism at any nesting depth.
        Publish-CycleContext -CycleStartTimeUtc ([string]$cycleCtx.cycleStartTimeUtc) -StatusPath $StatusFile `
            -RootCycleFolder ([string]$cycleCtx.rootCycleFolder) -CycleNumber ([int]$cycleCtx.cycleNumber) `
            -ParentID $nestedNodeID
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e8572ec44a49561c' -Arguments @{ logFile = "$LogFile" })
    } else {
        # --- REGION: OWNER: register + own the cycle (classic standalone path)
        $registered = Register-StandaloneCycle -StatusFilePath $StatusFile -HostPlatform $HostPlatform -Config $Config `
            -RepoRoot $RepoRoot -TestRoot $TestRoot -GuestList @($GuestKey) -StepNames @('Sequence')
        $SeqCycleStartTimeUtc = $registered.CycleStartTimeUtc
        $frameworkCommit  = $registered.FrameworkCommit
        $projectCommit    = $registered.ProjectCommit
        $LogFile          = $registered.LogFile

        Set-GuestVMName -GuestKey $GuestKey -VMName $VMName -Confirm:$false
        Set-GuestTopLevel -GuestKey $GuestKey -TopLevel $SequenceName -Confirm:$false
        Set-GuestStatus -GuestKey $GuestKey -Status 'running' -Confirm:$false
        Set-StepStatus -GuestKey $GuestKey -StepName 'Sequence' -Status 'running' -Confirm:$false
        Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_e8572ec44a49561c' -Arguments @{ logFile = "$LogFile" })

        # Open the per-step perf log for the cycle this run owns, so a standalone
        # sequence contributes rows on the same terms as a runner cycle. The nested
        # case is excluded by the enclosing -not $isNested block: a nested run
        # adopts the owner's cycle instead (Resume-PerfCycle) so both write one
        # cycle file. Soft-failing -- a perf problem must not fail the run.
        if (Get-Command -Name Start-PerfCycle -ErrorAction SilentlyContinue) {
            try {
                Start-PerfCycle -CycleStartTimeUtc $SeqCycleStartTimeUtc -HostPlatform $HostPlatform -Hostname (hostname) `
                    -HarnessCommit $frameworkCommit -ProjectCommit $projectCommit -Confirm:$false
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_99ba6b1738ddcff9' -Arguments @{ message = "$($_.Exception.Message)" })
            }
        }
    }

    Write-Output ""
    Write-Output "========"
    Write-Output "  Sequence: $SequenceName"
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_2be40d5be45b6d2f' -Arguments @{ count = "$($ChainPlan.fullChain.Count)"; totalSteps = "$totalSteps" })
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_9eecd5d18a0d7c74' -Arguments @{ startStep = "$StartStep"; stopLabel = "$stopLabel" })
    Write-Output "  VM:       $VMName"
    Write-Output "  Guest:    $GuestKey"
    Write-Output "========"

    Write-Output ""
    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_1e85bba01269d1fa')
    $stepIdx = 0
    foreach ($entry in $ChainEntries) {
        $marker = ($ChainPlan.fullChain.Count -gt 1) ? "--- " : ""
        Write-Output "  $marker$($entry.name) ($($entry.stepCount) step(s))"
        foreach ($step in $entry.sequence.steps) {
            $stepIdx++
            $m = ($stepIdx -ge $StartStep -and $stepIdx -le $effectiveStop) ? ">>" : "  "
            $desc = $step.description ?? $step.action
            Write-Output "  $m [$stepIdx] $($step.action): $desc"
        }
    }
    Write-Output ""

    # --- REGION: Run each chain entry that overlaps the requested step range
    # See https://yuruna.link/42010605-0304
    $regWait = 900
    if ($Config -and $Config.vmStart -is [System.Collections.IDictionary] -and
        $Config.vmStart.Contains('cachingProxyRegistryWaitSeconds')) {
        $regWait = [int]$Config.vmStart.cachingProxyRegistryWaitSeconds
    }
    if ($requiresCacheRegistry -and $cacheEndpoint -and $cacheEndpoint.EffectiveIP) {
        # VM preparation can overlap a cache rebuild. Check the required manifest
        # path at the last boundary before this direct sequence starts.
        $entryCache = Wait-CachingProxyServiceSettled -CacheIP $cacheEndpoint.EffectiveIP `
            -Port $cacheEndpoint.HttpPort -RegistryTimeoutSeconds $regWait -RequireRegistry
        foreach ($line in $entryCache.Lines) { Write-Output $line }
        if (-not $entryCache.Ready) {
            Write-Error ([string]$entryCache.Lines[-1])
            Save-SequenceRecoveryResult -ExitCode $ExitFailure
            exit $ExitFailure
        }
    }
    $script:TestSequenceOutcome = 'unknown'
    $script:TestSequenceReason  = ''
    try {
        # See https://yuruna.link/42010605-0303
        $result = Invoke-TestSequenceChain `
            -ChainEntries $ChainEntries `
            -ChainPlan $ChainPlan `
            -StartStep $StartStep `
            -EffectiveStop $effectiveStop `
            -StopStep $StopStep `
            -ChainTotalSteps $totalSteps `
            -HostPlatform $HostPlatform `
            -GuestKey $GuestKey `
            -VMName $VMName `
            -SequenceName $SequenceName `
            -ShowSensitive:$ShowSensitive
        if (-not $result.ok) {
            # Evidence first: the guest is still up and holding the state that failed.
            $failedVM = if ($result.finishedVmName) { [string]$result.finishedVmName } else { $VMName }
            Save-ChainFailureArtifact -VMName $failedVM -GuestKey $GuestKey -RepoRoot $RepoRoot -ModulesDir $ModulesDir
            $script:TestSequenceOutcome = 'fail'
            $script:TestSequenceReason  = "chain '$SequenceName' (StartStep=$StartStep)"
            exit $ExitFailure
        }
        if ($result.finishedVmName -ne $VMName) { $VMName = $result.finishedVmName }
        $script:TestSequenceOutcome = 'pass'
        exit $ExitOk
    } finally {
        # Ctrl+C cleanup: stop the VM so an interrupted run does not orphan
        # a half-baked guest holding host CPU + memory. Normal completion
        # leaves the VM running so the dev can ssh in and iterate. The disk
        # is retained on cancel too -- inspection via virsh / vmconnect /
        # utmctl stays available; only the running process is reclaimed.
        if ($script:CancelState -and $script:CancelState['Requested'] -and $VMName) {
            try {
                # Contract Stop-YurunaVM returns [bool] (only Start-YurunaVM returns the
                # { success; errorMessage } hashtable shape).
                if (Stop-YurunaVM -VMName $VMName -Confirm:$false -ErrorAction Stop) {
                    Write-Output (Format-YurunaOperatorMessage -Key 'runner.operator_be382a2694862437' -Arguments @{ vmName = "$VMName" })
                } else {
                    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_28891a03368609b9' -Arguments @{ vmName = "$VMName" })
                }
            } catch {
                Write-Warning (Format-YurunaOperatorMessage -Key 'runner.operator_847b851dc7bf561b' -Arguments @{ vmName = "$VMName"; message = "$($_.Exception.Message)" })
            }
        }
        Unregister-EntryPointCancelHandler
        # Finalize the status.json cycle row so the dashboard's history table
        # reflects this Debug-TestSequence run. 'unknown' (mid-try exit before
        # outcome was assigned) is recorded as 'fail' -- a cycle the operator
        # walked away from is closer to a failed cycle than a clean pass for
        # downstream automation (notification, retry, history pruning).
        $finalOutcome = if ($script:TestSequenceOutcome -eq 'pass') { 'pass' } else { 'fail' }
        Save-SequenceRecoveryResult -ExitCode ($finalOutcome -eq 'pass' ? $ExitOk : $ExitFailure)
        if ($isNested) {
            # NESTED: finalize only OUR node + seal OUR transcript. Do NOT
            # Complete-Run / Stop-LogFile / rename the folder -- those finalize the
            # OWNER's cycle, which this run does not own.
            if ($nestedNodeID -and (Get-Command Set-NestedRunStatus -ErrorAction SilentlyContinue)) {
                Set-NestedRunStatus -StatusPath $StatusFile -NodeID $nestedNodeID -Status $finalOutcome -ErrorMessage $script:TestSequenceReason
            }
            if (Get-Command Stop-NestedLogFile -ErrorAction SilentlyContinue) { Stop-NestedLogFile }
        } else {
            # OWNER: finalize the cycle row this run owns.
            if (Get-Command Set-StepStatus -ErrorAction SilentlyContinue) {
                Set-StepStatus -GuestKey $GuestKey -StepName 'Sequence' -Status $finalOutcome -ErrorMessage $script:TestSequenceReason -Confirm:$false
            }
            if (Get-Command Set-GuestStatus -ErrorAction SilentlyContinue) {
                Set-GuestStatus -GuestKey $GuestKey -Status $finalOutcome -Confirm:$false
            }
            if (Get-Command Complete-Run -ErrorAction SilentlyContinue) {
                $maxHistory = 30
                if ($Config -is [System.Collections.IDictionary] -and
                    $Config.cycle -is [System.Collections.IDictionary] -and
                    $Config.cycle.recentDisplayCount) {
                    $maxHistory = [int]$Config.cycle.recentDisplayCount
                }
                Complete-Run -OverallStatus $finalOutcome -MaxHistoryRuns $maxHistory
            }
            Stop-LogFile -Outcome $script:TestSequenceOutcome -Reason $script:TestSequenceReason
        }
    }
} finally {
    if ($completionSidecar -and $completionInvocation) {
        $completionOutcome = if ($script:TestSequenceOutcome -eq 'pass') { 'pass' }
            elseif ($null -eq $script:TestSequenceOutcome) { 'not-run' }
            else { 'fail' }
        $completionVMName = [string](Get-SequenceFinishedVMName)
        if (-not $completionVMName) { $completionVMName = [string]$VMName }
        $null = Write-SequenceCompletionSidecar -Path $completionSidecar -InvocationID $completionInvocation -SequenceName ([string]$SequenceName) -Outcome $completionOutcome -Reason ([string]$script:TestSequenceReason) -FinishedVMName $completionVMName
    }
    if (-not $isNested -and (Get-Command Exit-YurunaOneShotLease -ErrorAction SilentlyContinue)) {
        $null = Exit-YurunaOneShotLease -RuntimeDir $env:YURUNA_RUNTIME_DIR -Confirm:$false
    }
}
