<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42046a95-dbf3-4dd6-b06d-4ee539c58a98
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
    Stops an extension hosted in a VM or host process and records its stop intent.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$VMName,
    [Parameter(Mandatory)][ValidateSet('stash', 'download-agent', 'pool-control')][string]$ServiceKey,
    [Parameter(Mandatory)][string]$Area,
    [Parameter(Mandatory)][string]$ServiceName,
    [Parameter(Mandatory)][string]$CallerScript
)

# --- REGION: Confirm the service operation
# See https://yuruna.link/42e220c4-0008
if (-not $PSCmdlet.ShouldProcess($VMName, 'Stop the extension service and withdraw its advertisement')) { return }

$InformationPreference = 'Continue'

# --- REGION: Initialize service runtime
# See https://yuruna.link/42fffc2c-000b
# See https://yuruna.link/42162449-0004
# After the preference assignments above on purpose: an explicit level is the
# operator's choice and replaces this script's own default.
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv
$InformationPreference = $global:InformationPreference

Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Prelude.psm1') -Global -Force
$paths       = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$RepoRoot    = $paths.RepoRoot
$ModulesDir  = $paths.ModulesDir
$ExitOk      = Get-EntryPointExitCode -Outcome Ok
$ExitFailure = Get-EntryPointExitCode -Outcome Failure

# Every refusal below writes its Write-Error with -ErrorAction Continue before
# it exits: under a caller's ErrorActionPreference Stop a bare Write-Error
# would end this script before the exit that reports the code.
# Start-Syzygy's retire step runs this stop that way and reads the refusal
# from the exit code and $?.
if ($VMName -notmatch '^[a-zA-Z0-9._-]+$') {
    Write-Error "Invalid VMName '$VMName'. Only alphanumeric, dot, hyphen, and underscore are allowed." -ErrorAction Continue
    exit $ExitFailure
}

# --- REGION: Initialize host access
# See https://yuruna.link/42e220c4-0008
Import-Module (Join-Path $ModulesDir 'Test.HostContract.psm1') -Global -Force
Invoke-LibvirtGroupReExecIfNeeded -HostPlatform (Get-HostPlatform) -ScriptPath $PSCommandPath -BoundParameters $PSBoundParameters

$HostPlatform = Get-HostPlatform
if (-not $HostPlatform) { exit $ExitFailure }
Write-Information "Host platform: $HostPlatform" -InformationAction Continue
[void](Initialize-YurunaHost -RepoRoot $RepoRoot -HostPlatform $HostPlatform)

# --- REGION: Record the stop intent
# See https://yuruna.link/42e220c4-0008
# The stop is on record, and this service's operation lock held, before the
# first change: the reboot sweep and a host repair then honor the request
# instead of restarting the guest, and a concurrent Start cannot rebuild it
# mid-teardown. A request that cannot be recorded changes nothing.
Import-Module (Join-Path $RepoRoot 'framework/automation/Yuruna.Globalization.psm1') -Global -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.ServiceCensus.psm1') -Global -Force -DisableNameChecking
Import-Module (Join-Path $ModulesDir 'Test.YurunaDirectory.psm1') -Global -Force
Import-Module (Join-Path $ModulesDir 'Test.ExtensionService.psm1') -Global -Force
$runtimeDir = Initialize-YurunaRuntimeDir
$deployment = Get-ExtensionServiceDeploymentIdentity -Area $Area -RuntimeDir $runtimeDir
$hostingMode = if ($deployment.HostingMode -eq 'host-process') { 'host-process' } else { 'vm' }
$serviceOp = Enter-YurunaServiceOperation -HostingMode $hostingMode -Key $ServiceKey -VMName $VMName -Operation Stop -Script (Split-Path -Leaf $CallerScript) -Confirm:$false
if (-not $serviceOp.Proceed) {
    Write-Error $serviceOp.Message -ErrorAction Continue
    exit $ExitFailure
}
# Every exit below runs the finally at the end of this file, which records the
# result and releases the operation lock even inside a long-lived shell.
$serviceOpResult = 'failed'
$serviceOpFinalState = 'unknown'
try {

# --- REGION: Clear the service marker only after stopping a verified host process
$m = Read-ExtensionServiceMarker -Area $Area -RuntimeDir $runtimeDir
$hostProcessLeftRunning = $false
$markerLeftPresent = $false
if ($m) {
    if ($deployment.Pid) {
        # The shared identity-verified stop: name and recorded start time must
        # both match, re-read from the captured handle right before the kill. A
        # process it cannot verify, or a stop that raised, is named here; the
        # incomplete stop is reported below.
        $confirmArgs = @{}
        if ($PSBoundParameters.ContainsKey('Confirm')) { $confirmArgs.Confirm = $PSBoundParameters['Confirm'] }
        $hostStop = Stop-ExtensionServiceHostProcess -Deployment $deployment -Area $Area @confirmArgs
        $hostProcessLeftRunning = [bool]$hostStop.LeftRunning
        $unverifiedReason = if ($hostStop.StopError) { [string]$hostStop.StopError }
            elseif (-not $hostStop.IdentityVerified -and $hostStop.LeftRunning) { [string]$hostStop.Reason }
            else { '' }
        if ($unverifiedReason) {
            Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_poolcontrol_pid_unverified' -Arguments @{
                    pid = [string]$deployment.Pid; reason = $unverifiedReason })
        }
    }
    if (-not $hostProcessLeftRunning) {
        $markerLeftPresent = -not (Remove-ExtensionServiceMarker -Area $Area -RuntimeDir $runtimeDir -Confirm:$false)
        if (-not $markerLeftPresent) {
            Write-Information "  Cleared $Area marker (host will drop from Extension hosts)." -InformationAction Continue
        }
    }
}

if ($hostProcessLeftRunning -or $markerLeftPresent) {
    $serviceOpFinalState = if ($hostProcessLeftRunning) { 'host-process-running' } else { 'marker-present' }
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_poolcontrol_stop_incomplete' -Arguments @{ pid = [string]$deployment.Pid })
    exit $ExitFailure
}

# --- REGION: Publish the service withdrawal
# Publish the removal NOW: regenerate host.registration.json so the marker's absence
# (activeExtensions drops this service) reaches the aggregator on its next poll,
# without waiting for a cycle.
try {
    Set-Variable -Name '__YurunaHostID' -Scope Global -Value (Get-YurunaHostID)
    Import-Module (Join-Path $ModulesDir 'Test.Capability.psm1') -Global -Force
    if (Write-HostRegistrationRecord -HostPlatform $HostPlatform -RepoRoot $RepoRoot) {
        Write-Information "  Refreshed host.registration.json (host drops from Extension hosts within one aggregator poll)." -InformationAction Continue
    }
} catch { Write-Verbose "registration refresh: $($_.Exception.Message)" }

# --- REGION: Release the host port forwards
# See https://yuruna.link/42e220c4-0008
# Every forward the start added is recorded under this service's area as its
# owner, so only those go; another service's forwards stay. Released before
# the guest is touched, and whether or not the host still has it: a forward
# left behind keeps a host port (on UTM, a forwarder process) pointed at an
# address nothing answers on until this owner's next start re-points it.
[void](Remove-PortForwarding -Owner $Area -Confirm:$false)

# --- REGION: Stop the VM
# See https://yuruna.link/42e220c4-0008
$state = Get-VMState -VMName $VMName
if ($state -eq 'absent') {
    Write-Information "  VM '$VMName' not registered with $HostPlatform." -InformationAction Continue
} elseif ($state -in @('stopped', 'shutoff')) {
    Write-Information "  VM '$VMName' is already stopped." -InformationAction Continue
} else {
    Write-Information "Stopping '$VMName' (current state: $state)..." -InformationAction Continue
    $ok = Stop-YurunaVM -VMName $VMName -Confirm:$false
    if (-not $ok) {
        Write-Warning "Stop-YurunaVM returned `$false; escalating to Stop-YurunaVMForce..."
        [void](Stop-YurunaVMForce -VMName $VMName -StopTimeoutSeconds 20 -Confirm:$false)
    }
}

# --- REGION: Remove the VM and its files
# See https://yuruna.link/42e220c4-0008
Write-Information "Removing VM '$VMName' and its on-disk files..." -InformationAction Continue
Remove-GuestVMQuietly -VMName $VMName -SkipStop -BestEffort

# --- REGION: Verify the final VM state
# Confirmed only by a final reading of absent: a removal that left the VM
# registered is a failed stop, and the stop request still stands.
$finalState = Get-VMState -VMName $VMName
$serviceOpFinalState = [string]$finalState
if ($hostProcessLeftRunning) {
    $serviceOpFinalState = 'host-process-running'
    Write-Warning (Format-YurunaOperatorMessage -Key 'runner.service_poolcontrol_stop_incomplete' -Arguments @{ pid = [string]$deployment.Pid })
    exit $ExitFailure
}
if ($finalState -eq 'absent') {
    $serviceOpResult = 'confirmed'
    Write-Information "$ServiceName service stopped; marker cleared; VM '$VMName' and its files removed." -InformationAction Continue
    exit $ExitOk
}
Write-Warning "VM '$VMName' final state: $finalState (expected absent after removal). Inspect via the host's tooling, then re-run or use Remove-TestVM.ps1."
exit $ExitFailure
} finally {
    [void](Exit-YurunaServiceOperation -Context $serviceOp -Result $serviceOpResult -FinalState $serviceOpFinalState -Confirm:$false)
}
