<#PSScriptInfo
.VERSION 2026.12.18
.GUID 429e89fa-f380-4a1b-8768-7b52c7f86767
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
    Set a pool's configuredState (run | paused | drain) -- the operator control plane.
.DESCRIPTION
    Pool administrator CLI. Sets the field that gates the runner: every
    member pulls the configuration each cycle and reconciles. run = cycle normally;
    paused = finish the in-flight cycle then hold (re-checking each ~30s) until
    run returns; drain = stop after the current cycle (the runner process exits;
    re-add + restart to rejoin). In-flight cycles always complete -- pause/drain
    never corrupt an accumulating cycle.
.PARAMETER PoolID
    Target pool ID.
.PARAMETER State
    run | paused | drain.
.EXAMPLE
    operate/pool/Set-PoolConfiguredState.ps1 -PoolID lab -State paused
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$PoolID,
    [Parameter(Mandatory)][ValidateSet('run', 'paused', 'drain')][string]$State,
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
if (-not $pool) { Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_945821c2fef42ae6' -Arguments @{ poolID = "$PoolID" }) -ErrorAction Continue; exit $ExitFailure }
Write-Information "pools.$PoolID.configuredState: $($pool['configuredState']) -> $State"
$pool['configuredState'] = $State

# --- REGION: Save, commit and push
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message "pool: $PoolID configuredState=$State" -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }

Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_59650e3f07b2342b' -Arguments @{ poolID = "$PoolID"; state = "$State" }) -InformationAction Continue
exit $ExitOk
