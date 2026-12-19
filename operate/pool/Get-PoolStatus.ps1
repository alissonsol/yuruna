<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422c4baa-b4df-4b35-a65a-b6bdf04ee952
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
    Read-only: show pools, members, configuredState, and each pool's framework and
    project repositories from the configuration store.
.DESCRIPTION
    Pool administrator CLI (read-only -- never writes/commits). Clones/pulls the configuration
    store and prints each pool's membership + configuredState + repositories. Live
    host health is on the Grafana Yuruna hosts dashboard (the aggregator); this reports
    the authored CONFIGURATION.
.PARAMETER PoolID
    Optional: restrict output to one pool.
.EXAMPLE
    ./Get-PoolStatus.ps1
    ./Get-PoolStatus.ps1 -PoolID lab
#>

[CmdletBinding()]
param(
    [string]$PoolID,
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

# --- REGION: Report
$doc   = Read-YurunaPoolsDoc -ConfigurationDir $t.ConfigurationDir
$pools = @($doc['pools'] | Where-Object { $_ -is [System.Collections.IDictionary] })
if ($PoolID) { $pools = @($pools | Where-Object { [string]$_['poolID'] -eq $PoolID }) }
if ($pools.Count -eq 0) {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_11ce0062a4d872e8' -Arguments @{ poolID = "$(if ($PoolID) { " matching '$PoolID'" })" }) -InformationAction Continue
    exit $ExitOk
}

foreach ($p in $pools) {
    $members = @($p['members'])
    $repositories = if ($p['repositories'] -is [System.Collections.IDictionary]) { $p['repositories'] } else { $null }
    Write-Information "" -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_fe92e0ad4340efe9' -FormatValues ($p['poolID'], $(if ($p['poolGuid']) { $p['poolGuid'] } else { '-' }), $(if ($p['displayName']) { $p['displayName'] } else { '-' }), $(if ($p['configuredState']) { $p['configuredState'] } else { 'run' })) -FormatBindings @{ poolID = '0'; else = '1'; else2 = '2'; run = '3' }) -InformationAction Continue
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_5353aae93ac87aae' -FormatValues ($members.Count, $(if ($members.Count) { $members -join ', ' } else { '(none)' })) -FormatBindings @{ count = '0'; none = '1' }) -InformationAction Continue
    if ($repositories) {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_41a636e6dabd5864' -Arguments @{ frameworkUrl = [string]$repositories['frameworkUrl']; projectUrl = [string]$repositories['projectUrl'] }) -InformationAction Continue
    } else {
        Write-Information (Format-YurunaOperatorMessage -Key 'runner.pool_status_repositories_none') -InformationAction Continue
    }
}
exit $ExitOk
