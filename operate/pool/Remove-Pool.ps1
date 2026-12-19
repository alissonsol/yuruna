<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422d18ba-e16c-4e00-929c-adfa86bc8abe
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
    Delete a pool from the LAN pool configuration repository (pools.yml).
.DESCRIPTION
    Pool administrator CLI. Removes the pool with -PoolID. Refuses to delete a pool that
    still has members unless -Force is given, so a host is never silently
    orphaned from a pool it thinks it is in. Schema-validates, then commits +
    pushes. Runners PULL this configuration read-only. See docs/pool-admin.md.
.PARAMETER PoolID
    Pool ID to delete.
.PARAMETER Force
    Delete even when the pool still has members[].
.EXAMPLE
    ./Remove-Pool.ps1 -PoolID lab
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$PoolID,
    [switch]$Force,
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

# --- REGION: Open the configuration store
$open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $ConfigurationGitUrl -ConfigurationDir $ConfigurationDir -Confirm:$false
$t = $open.Target
if (-not $open.Ok) { Write-Error $open.Error -ErrorAction Continue; exit $ExitFailure }

# --- REGION: Apply the change
$doc  = Read-YurunaPoolsDoc -ConfigurationDir $t.ConfigurationDir
$pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID $PoolID
if (-not $pool) {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_9dad0192303cf1bf' -Arguments @{ poolID = "$PoolID" }) -InformationAction Continue
    exit $ExitOk
}
$members = @($pool['members'])
if ($members.Count -gt 0 -and -not $Force) {
    Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_72dd796e6196e3b1' -Arguments @{ poolID = "$PoolID"; count = "$($members.Count)" }) -ErrorAction Continue
    exit $ExitFailure
}

$doc['pools'] = @(@($doc['pools']) | Where-Object { -not (($_ -is [System.Collections.IDictionary]) -and ([string]$_['poolID'] -eq $PoolID)) })

# --- REGION: Save, commit and push
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message "pool: delete $PoolID" -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }

Write-Information "Pool '$PoolID' deleted." -InformationAction Continue
exit $ExitOk
