<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42e5b8b9-d9cd-4ae5-92e1-a3fd96227e6c
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna pool administrator
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES powershell-yaml
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Remove a host (by stable hostID) from a pool's members[].
.DESCRIPTION
    Pool administrator CLI. Removing a host from members[] stops the aggregator labeling
    its telemetry under this pool. To GRACEFULLY retire a running host, set its
    configuredState to drain first (Set-PoolConfiguredState) so it finishes its cycle
    and stops, THEN remove it here. Idempotent.

    Distinct from Remove-PoolHost, which purges a stale host outright: it deletes
    the host's NAS identity record and archived cycle folders, strips it from EVERY
    pool, and evicts it from the aggregator's live view.
.PARAMETER PoolID
    Target pool ID.
.PARAMETER Exclude
    Remove the host from every pool and persist an auto-enrollment exclusion.
    PoolID may be omitted; the exclusion also applies to an already-unpooled host.
.PARAMETER HostID
    Stable hostID to remove (runtime/host.uuid, 42-prefixed 32-hex). The GUID-dashed
    spelling every panel and UI reveals a full id in is accepted too, so a value
    copied off one works as pasted.
.EXAMPLE
    ./Remove-PoolMembership.ps1 -PoolID lab -HostID 42abcdef0123456789abcdef01234567
.EXAMPLE
    ./Remove-PoolMembership.ps1 -PoolID lab -HostID 42abcdef-0123-4567-89ab-cdef01234567
#>

[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Pool')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Pool')]
    [Parameter(ParameterSetName = 'Exclude')][string]$PoolID,
    [Parameter(Mandatory, ParameterSetName = 'Exclude')][switch]$Exclude,
    [Parameter(Mandatory)][string]$HostID,
    [string]$ConfigurationGitUrl,
    [string]$ConfigurationDir
)

Import-Module (Join-Path $PSScriptRoot '../../framework/automation/Yuruna.Globalization.psm1') -DisableNameChecking
$ErrorActionPreference = 'Stop'
$InformationPreference = 'Continue'

# --- REGION: Log level from environment
# See https://yuruna.link/42162449-0004
# After the preference assignments above on purpose: an explicit level is the
# operator's choice and replaces this script's own default. $InformationPreference
# is re-read afterwards because the script-scoped assignment above shadows the
# global the cascade writes.
Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv
$InformationPreference = $global:InformationPreference

Import-Module (Join-Path $PSScriptRoot '../../framework/runner/modules/Test.Prelude.psm1') -Global -Force
$paths       = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$ModulesDir  = $paths.ModulesDir
Initialize-YurunaEntryPointModuleSet -For PoolAdmin -ModulesDir $ModulesDir
$ExitOk      = Get-EntryPointExitCode -Outcome Ok
$ExitFailure = Get-EntryPointExitCode -Outcome Failure
# The failure paths below pass -ErrorAction Continue: under the strict
# preference above, a bare Write-Error would itself terminate and skip
# the clean exit-code path.
Import-Module powershell-yaml -ErrorAction Stop

# --- REGION: Validate the arguments
$canonicalHostID = ConvertTo-YurunaHostID -Value $HostID
if (-not $canonicalHostID) {
    Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_793bb6d734b490d5' -Arguments @{ hostID = "$HostID" }) -ErrorAction Continue
    exit $ExitFailure
}
$HostID = $canonicalHostID
# The spelling every line below shows the operator, which is the one the
# dashboard and the pool-control UI reveal a full id in; $HostID itself stays
# the canonical key the store is read and written with.
$shownHostID = Format-YurunaHostID -HostID $HostID

# --- REGION: Open the configuration store
$open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $ConfigurationGitUrl -ConfigurationDir $ConfigurationDir -Confirm:$false
$t = $open.Target
if (-not $open.Ok) { Write-Error $open.Error -ErrorAction Continue; exit $ExitFailure }

# --- REGION: Apply the change
$doc  = Read-YurunaPoolsDoc -ConfigurationDir $t.ConfigurationDir
$changed = $false
if ($Exclude) {
    $selectedPools = @($doc['pools'])
} else {
    $pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID $PoolID
    if (-not $pool) { Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_610916ed46dbb06b' -Arguments @{ poolID = "$PoolID" }) -ErrorAction Continue; exit $ExitFailure }
    $selectedPools = @($pool)
}
foreach ($pool in $selectedPools) {
    $members = @($pool['members'])
    if ($members -contains $HostID) {
        $pool['members'] = @($members | Where-Object { $_ -ne $HostID })
        $changed = $true
    }
    if (Update-YurunaPoolRingCanary -Pool $pool -HostID $HostID) { $changed = $true }
}
if ($Exclude) {
    if ($doc['autoEnrollment'] -isnot [System.Collections.IDictionary]) { $doc['autoEnrollment'] = [ordered]@{} }
    $excluded = @($doc['autoEnrollment']['excluded'] | Where-Object { $_ })
    if ($excluded -notcontains $HostID) {
        $doc['autoEnrollment']['excluded'] = @($excluded) + @($HostID)
        $changed = $true
    }
}
if (-not $changed) {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_5938fa2155471b2b' -Arguments @{ shownHostId = "$shownHostID"; poolID = "$PoolID" }) -InformationAction Continue
    exit $ExitOk
}

# --- REGION: Save, commit and push
$message = if ($Exclude) { "pool: exclude $HostID from auto-enrollment" } else { "pool: remove $HostID from $PoolID" }
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message $message -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }

Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_49dca05bbccf311f' -Arguments @{ shownHostId = "$shownHostID"; poolID = "$PoolID" }) -InformationAction Continue
exit $ExitOk
