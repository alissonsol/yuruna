<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f6a7b8-9c0d-4e1f-af2a-3b4c5d6e7f8a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna host-repair repair lab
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
    Repair a wedged local hypervisor and leave the runner, its services and
    the listener running again -- or report exactly why it did not.
.DESCRIPTION
    See https://yuruna.link/42010605-0070.
.PARAMETER Tier
    restart (orders 0-4) or full (orders 0-6, local only).
.PARAMETER MaxRung
    A rung name; it only lowers the tier's ceiling.
.PARAMETER ConfigPath
    The runner configuration to restart with; by default the runner's
    recorded configuration, then the checkout's configured default path.
.PARAMETER Force
    Proceed past the healthy-cycle check: a responsive hypervisor with a
    healthy runner gets rung 1 (reclaim and verified restart) and no higher.
.PARAMETER AllowHardStop
    Permit a hard stop of UTM and its guest helpers when a graceful quit
    does not finish. Local requests only.
.PARAMETER RestoreServiceVMName
    Service VMs of unknown state to restore after a hypervisor restart.
.PARAMETER LeaveStoppedServiceVMName
    Service VMs of unknown state to leave stopped.
.PARAMETER Resume
    Retry the one unresolved request with its stored policy.
.PARAMETER DisposeObligation
    Record that outstanding obligations (service:<key>, endpoint:<key>,
    runner, listener, controls) were handled outside the repair.
.PARAMETER RequestID
    A request already admitted by the listener, pool-control or the runner;
    it carries no policy of its own.
.PARAMETER DeadlineTickMs
    The invocation's total expiry on the boot-relative tick clock, from a
    parent process; it can only shorten the budget.
.PARAMETER PreAdmissionDeadlineTickMs
    The startup expiry from a parent process; it can only shorten it.
.OUTPUTS
    Preview: one Yuruna.HostRepairPreview object. Executing: nothing on the
    success stream; the verdict is the exit code, the private journal and the
    public runtime/host-repair.state.json.
      0  repaired, already-healthy, preview, disposed
      1  refused, failed
      2  partial, still-unresponsive, abandoned
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'New')]
param(
    [Parameter(ParameterSetName = 'New')][ValidateSet('restart', 'full')][string]$Tier = 'restart',
    [Parameter(ParameterSetName = 'New')][ValidateSet('probe', 'reclaim', 'start-if-stopped', 'restart-if-hung', 'restart-broker', 'reapply-settings', 'reinstall', 'reboot')][string]$MaxRung,
    [Parameter(ParameterSetName = 'New')][ValidateNotNullOrEmpty()][string]$ConfigPath,
    [Parameter(ParameterSetName = 'New')][switch]$Force,
    [Parameter(ParameterSetName = 'New')][switch]$AllowHardStop,
    [Parameter(ParameterSetName = 'New')][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')][string[]]$RestoreServiceVMName,
    [Parameter(ParameterSetName = 'New')][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')][string[]]$LeaveStoppedServiceVMName,
    [Parameter(ParameterSetName = 'Resume', Mandatory)][switch]$Resume,
    [Parameter(ParameterSetName = 'Dispose', Mandatory)][ValidatePattern('^(service:[a-z0-9][a-z0-9-]{0,62}|endpoint:[a-z0-9][a-z0-9-]{0,62}|runner|listener|controls)$')][string[]]$DisposeObligation,
    [Parameter(ParameterSetName = 'Internal', Mandatory)][ValidatePattern('^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')][string]$RequestID,
    [ValidateRange(1, [long]::MaxValue)][long]$DeadlineTickMs,
    [ValidateRange(1, [long]::MaxValue)][long]$PreAdmissionDeadlineTickMs
)

# --- REGION: Initialize environment
Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
# $WhatIfPreference is process-ambient: left set, every SupportsShouldProcess
# function reached transitively -- module-initialization helpers included --
# would run in preview, and some fail outright. This script implements its own
# read-only preview, so it records the request and clears the preference.
$script:HostRepairPreview = [bool]$WhatIfPreference
$WhatIfPreference = $false

# Restored in finally, null-aware: an in-process caller keeps its own
# preferences and environment, and an unset variable is removed rather than
# left empty (an empty variable is still inherited by children).
$savedPreference = @{
    Confirm = $ConfirmPreference; ErrorAction = $ErrorActionPreference; Information = $InformationPreference
}
$savedEnvironment = @{}
foreach ($name in @('YURUNA_NONINTERACTIVE', 'YURUNA_RUNTIME_DIR', 'YURUNA_LOG_DIR', 'YURUNA_ROOT')) {
    $savedEnvironment[$name] = @{ Present = (Test-Path -LiteralPath "Env:$name"); Value = [Environment]::GetEnvironmentVariable($name) }
}
$ConfirmPreference = 'None'
$InformationPreference = 'Continue'
$ErrorActionPreference = 'Stop'
# Before any relaunch: the relaunched child inherits the environment.
$env:YURUNA_NONINTERACTIVE = '1'
$exitCode = 1
$phase = 'startup'
try {
    # --- REGION: Import operation modules
    Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Prelude.psm1') -Global -Force -DisableNameChecking
    $paths = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
    $moduleSet = (Get-Command Initialize-YurunaEntryPointModuleSet).Parameters['For'].Attributes |
        Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } | ForEach-Object { $_.ValidValues }
    if (@($moduleSet) -notcontains 'Repair') {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.host_repair_command_missing' -Arguments @{ command = 'Initialize-YurunaEntryPointModuleSet -For Repair'; module = 'Test.Prelude' })
        exit 1
    }
    Initialize-YurunaEntryPointModuleSet -For Repair -ModulesDir $paths.ModulesDir

    $budgetArguments = @{}
    if ($PSBoundParameters.ContainsKey('DeadlineTickMs')) { $budgetArguments.ExpiryTick = $DeadlineTickMs }
    if ($PSBoundParameters.ContainsKey('PreAdmissionDeadlineTickMs')) { $budgetArguments.PreAdmissionExpiryTick = $PreAdmissionDeadlineTickMs }
    $budget = New-HostRepairBudget @budgetArguments
    $preAdmission = Get-HostRepairPhaseDeadline -Budget $budget -Phase PreAdmission

    $closure = Assert-HostRepairCommandSet -Stage Startup -Preview:$script:HostRepairPreview
    if (-not $closure.Complete) {
        for ($i = 0; $i -lt $closure.Missing.Count; $i++) {
            Write-HostRepairLog -Key 'runner.host_repair_command_missing' -Arguments @{ command = $closure.Missing[$i]; module = $closure.MissingModule[$i] } -Level Warning -ConsoleOnly
        }
        exit 1
    }
    $protocol = Get-HostRepairProtocolVersion -RepoRoot $paths.RepoRoot
    if (-not $protocol.Valid) {
        Write-HostRepairLog -Key 'runner.host_repair_protocol_mismatch' -Arguments @{ path = "$($protocol.Path)"; found = "$($protocol.Version)"; expected = "$($protocol.Expected)" } -Level Warning -ConsoleOnly
        exit 1
    }
    $hostPlatform = Get-HostPlatform

    if (-not $script:HostRepairPreview) {
        $phase = 'relaunch'
        # From this script's own scope, so the relaunch forwards this script
        # and its parameters; the ticks travel with them so the child keeps
        # this budget instead of starting a new one.
        $forward = New-HostRepairRelaunchParameter -BoundParameters $PSBoundParameters -Budget $budget
        Invoke-LibvirtGroupReExecIfNeeded -HostPlatform $hostPlatform -ScriptPath $PSCommandPath -BoundParameters $forward
        try {
            Import-Module powershell-yaml -Global -ErrorAction Stop
        } catch {
            Write-HostRepairLog -Key 'runner.host_repair_refused' -Arguments @{ reason = 'yaml-module-missing' } -Level Warning -ConsoleOnly
            exit 1
        }
        $yaml = Assert-HostRepairCommandSet -Stage Startup
        if (-not $yaml.Complete) {
            for ($i = 0; $i -lt $yaml.Missing.Count; $i++) {
                Write-HostRepairLog -Key 'runner.host_repair_command_missing' -Arguments @{ command = $yaml.Missing[$i]; module = $yaml.MissingModule[$i] } -Level Warning -ConsoleOnly
            }
            exit 1
        }
    }

    # --- REGION: Initialize host access
    $phase = 'driver'
    [void](Initialize-YurunaHost -RepoRoot $paths.RepoRoot -HostPlatform $hostPlatform)
    $driver = Assert-HostRepairCommandSet -HostPlatform $hostPlatform -Stage Driver
    if (-not $driver.Complete) {
        for ($i = 0; $i -lt $driver.Missing.Count; $i++) {
            Write-HostRepairLog -Key 'runner.host_repair_command_missing' -Arguments @{ command = $driver.Missing[$i]; module = $driver.MissingModule[$i] } -Level Warning -ConsoleOnly
        }
        exit 1
    }

    # --- REGION: Resolve the repair context
    $phase = 'context'
    $mode = switch ($PSCmdlet.ParameterSetName) {
        'Internal' { 'Claim' }
        'Resume' { 'Resume' }
        'Dispose' { 'Dispose' }
        default { 'New' }
    }
    $contextArguments = @{ Paths = $paths; HostPlatform = $hostPlatform; Preview = $script:HostRepairPreview; Deadline = $preAdmission }
    $targetRequest = $null
    if ($mode -eq 'Claim') { $targetRequest = Read-YurunaHostRepairRequest -RequestID $RequestID }
    elseif ($mode -in @('Resume', 'Dispose')) { $targetRequest = Get-HostOperationActiveRequest }
    # A host update shares the journal; its controller continues it and its
    # own command releases it, so a repair never adopts one.
    if ($targetRequest -and [string]$targetRequest['kind'] -and [string]$targetRequest['kind'] -cne 'host-repair') {
        Write-HostRepairLog -Key 'runner.host_repair_other_kind' -Arguments @{ requestID = "$($targetRequest['requestId'])" } -Level Warning -ConsoleOnly
        exit 1
    }
    # A disposition touches only the journal and the runner gate. Resolving a
    # configuration it never uses would let an ambiguous or deleted one keep
    # an abandoned request -- and every admission behind it -- blocked.
    if ($mode -eq 'Dispose') { $contextArguments.NoConfig = $true }
    if ($targetRequest) {
        if ($targetRequest['runtimeDir']) { $contextArguments.RequestRuntimeDir = [string]$targetRequest['runtimeDir'] }
        if ($mode -ne 'Dispose') {
            if ($targetRequest['recovery'] -is [System.Collections.IDictionary] -and $targetRequest['recovery']['configPath']) {
                $contextArguments.RecoveryConfigPath = [string]$targetRequest['recovery']['configPath']
            } elseif ($targetRequest['context'] -is [System.Collections.IDictionary] -and $targetRequest['context']['configPath']) {
                $contextArguments.ConfigPath = [string]$targetRequest['context']['configPath']
            }
        }
    }
    if ($PSBoundParameters.ContainsKey('ConfigPath')) { $contextArguments.ConfigPath = $ConfigPath }
    $context = Resolve-HostRepairContext @contextArguments
    if (-not $script:HostRepairPreview -and $context.Resolved) {
        # outer.log and every child find the owning runtime through this
        # variable; a stray log directory would let an indirect degradation
        # emit write a cycle-events file nobody reads.
        $env:YURUNA_RUNTIME_DIR = [string]$context.RuntimeDir
        Remove-Item -LiteralPath Env:YURUNA_LOG_DIR -ErrorAction SilentlyContinue -Confirm:$false
    }
    $identity = Get-HostRepairOperatorIdentity -HostPlatform $hostPlatform -RuntimeDir ([string]$context.RuntimeDir) -Deadline $preAdmission
    if ($identity.Allowed -and $identity.SessionKind -in @('Remote', 'Unknown')) {
        Write-HostRepairLog -Key 'runner.host_repair_session_passive' -Arguments @{ sessionKind = "$($identity.SessionKind)" } -Preview:$script:HostRepairPreview
    }

    # --- REGION: Run the repair worker
    $phase = 'worker'
    $workerArguments = @{
        Context = $context; Budget = $budget; Identity = $identity; Mode = $mode; Preview = $script:HostRepairPreview; Confirm = $false
    }
    if ($mode -eq 'New') {
        $workerArguments.Policy = @{
            tier = $Tier; maxRung = $MaxRung; force = [bool]$Force; allowHardStop = [bool]$AllowHardStop
            restoreServiceVmName = [string[]]@($RestoreServiceVMName); leaveStoppedServiceVmName = [string[]]@($LeaveStoppedServiceVMName)
        }
    }
    if ($mode -eq 'Claim') { $workerArguments.RequestID = $RequestID }
    if ($mode -eq 'Dispose') { $workerArguments.DisposeObligation = $DisposeObligation }
    $result = Invoke-HostRepairWorker @workerArguments
    if ($script:HostRepairPreview) { Write-Output $result.plan }
    Write-HostRepairSummary -Result $result -Preview:$script:HostRepairPreview
    $exitCode = [int]$result.exitCode
} catch {
    try {
        Write-Warning (Format-YurunaOperatorMessage -Key 'runner.host_repair_unexpected_error' -Arguments @{ phase = "$phase"; message = "$($_.Exception.Message)" })
    } catch {
        Write-Verbose "Invoke-HostRepair: $phase failed: $($_.Exception.Message)"
    }
    $exitCode = 1
} finally {
    # --- REGION: Restore the caller environment
    # The environment first: once the caller's confirmation preference is
    # back, Remove-Item could ask to confirm, and a noninteractive session
    # would then leave the variable behind.
    foreach ($name in $savedEnvironment.Keys) {
        if ($savedEnvironment[$name].Present) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name].Value) }
        else { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue -Confirm:$false }
    }
    $ConfirmPreference = $savedPreference.Confirm
    $ErrorActionPreference = $savedPreference.ErrorAction
    $InformationPreference = $savedPreference.Information
}

# --- REGION: Completion
exit $exitCode
