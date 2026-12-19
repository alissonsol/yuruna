<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42236cc8-c3f9-4b02-a1e7-01d2a329be23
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
    Add a host (by stable hostID) to a pool's members[] in the configuration store.
.DESCRIPTION
    Pool administrator CLI. members[] is the single source of truth for membership: a
    runner finds its own pool by locating its hostID here, and the aggregator
    labels its telemetry accordingly. Idempotent. The HostID is the host's
    runtime/host.uuid (42-prefixed 32-hex). The pool must already exist (New-Pool).
.PARAMETER PoolID
    Target pool ID.
.PARAMETER HostID
    Stable hostID to add (runtime/host.uuid, 42-prefixed 32-hex). The GUID-dashed
    spelling every panel and UI reveals a full id in is accepted too, so a value
    copied off one works as pasted.
.PARAMETER MoveExisting
    Remove this host from another pool before adding it to PoolID. Without this
    switch, existing membership in another pool is refused.
.EXAMPLE
    ./Add-PoolMembership.ps1 -PoolID lab -HostID 42abcdef0123456789abcdef01234567
.EXAMPLE
    ./Add-PoolMembership.ps1 -PoolID lab -HostID 42abcdef-0123-4567-89ab-cdef01234567
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$PoolID,
    [Parameter(Mandatory)][string]$HostID,
    [string]$ConfigurationGitUrl,
    [string]$ConfigurationDir,
    [switch]$MoveExisting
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
$pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID $PoolID
if (-not $pool) { Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_945821c2fef42ae6' -Arguments @{ poolID = "$PoolID" }) -ErrorAction Continue; exit $ExitFailure }

# One pool per host: reject membership in another pool unless -MoveExisting
# explicitly removes that membership first.
foreach ($p in @($doc['pools'])) {
    if (($p -is [System.Collections.IDictionary]) -and ([string]$p['poolID'] -ne $PoolID) -and (@($p['members']) -contains $HostID)) {
        if ($MoveExisting) {
            $p['members'] = @($p['members'] | Where-Object { $_ -and [string]$_ -ne $HostID })
            continue
        }
        Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_2cbc230f4adcaeac' -Arguments @{ shownHostId = "$shownHostID"; poolID = "$($p['poolID'])" }) -ErrorAction Continue
        exit $ExitFailure
    }
}

$members = @($pool['members'] | Where-Object { $_ })
if ($members -contains $HostID) {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_824e13f7776d01ec' -Arguments @{ shownHostId = "$shownHostID"; poolID = "$PoolID" }) -InformationAction Continue
    exit $ExitOk
}
$pool['members'] = @($members + $HostID)

# --- REGION: Save, commit and push
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message "pool: add $HostID to $PoolID" -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }

Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_bba4a8e964d8063d' -Arguments @{ shownHostId = "$shownHostID"; poolID = "$PoolID" }) -InformationAction Continue
exit $ExitOk
