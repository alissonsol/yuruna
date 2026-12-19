<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42b7c714-750f-4b13-9c64-3f688f1db47d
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
    Move a re-keyed host's pool membership in one configuration-store commit.
.DESCRIPTION
    Replaces the old host ID with the new one in pools.yml. If the new ID is
    already assigned to a pool, that assignment wins and the old ID is only
    removed. The auto-enrollment exclusion, if present, follows the new ID.
    An absent old ID is a successful retry. The whole change is saved and
    pushed once, so a failed write cannot leave a half-moved membership.
.PARAMETER OldHostID
    The retired 42-prefixed host ID.
.PARAMETER NewHostID
    The live 42-prefixed host ID.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$OldHostID,
    [Parameter(Mandatory)][string]$NewHostID,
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
$paths = Initialize-YurunaEntryPoint -ScriptRoot $PSScriptRoot -InsideSubfolder
$ModulesDir = $paths.ModulesDir
Initialize-YurunaEntryPointModuleSet -For PoolAdmin -ModulesDir $ModulesDir
$ExitOk = Get-EntryPointExitCode -Outcome Ok
$ExitFailure = Get-EntryPointExitCode -Outcome Failure
# The failure paths below pass -ErrorAction Continue: under the strict
# preference above, a bare Write-Error would itself terminate and skip
# the clean exit-code path.
Import-Module powershell-yaml -ErrorAction Stop

# --- REGION: Validate the arguments
$old = ConvertTo-YurunaHostID -Value $OldHostID
$new = ConvertTo-YurunaHostID -Value $NewHostID
if (-not $old -or -not $new -or $old -eq $new) {
    Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_793bb6d734b490d5' -Arguments @{ hostID = "$OldHostID -> $NewHostID" }) -ErrorAction Continue
    exit $ExitFailure
}

# --- REGION: Open the configuration store
$open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $ConfigurationGitUrl -ConfigurationDir $ConfigurationDir -Confirm:$false
$t = $open.Target
if (-not $open.Ok) { Write-Error $open.Error -ErrorAction Continue; exit $ExitFailure }

# --- REGION: Apply the change
$doc = Read-YurunaPoolsDoc -ConfigurationDir $t.ConfigurationDir
$oldPool = $null
$newPool = $null
foreach ($p in @($doc['pools'])) {
    if ($p -isnot [System.Collections.IDictionary]) { continue }
    if (@($p['members']) -contains $old) { $oldPool = $p }
    if (@($p['members']) -contains $new) { $newPool = $p }
}
$changed = $false
if ($oldPool) {
    $previousMembers = @($oldPool['members'])
    $members = @($previousMembers | Where-Object { $_ -ne $old })
    if (-not $newPool) { $members = @($members + $new) }
    $poolID = $oldPool['poolID']
    Write-Information "pools.$poolID.members: $($previousMembers -join ', ') -> $($members -join ', ')" -InformationAction Continue
    $oldPool['members'] = $members
    # The canary role moves with the identity only when the new id is a member of
    # the same pool afterwards.
    $replacement = if (-not $newPool -or [object]::ReferenceEquals($newPool, $oldPool)) { $new } else { '' }
    $ring = $oldPool['canaryRing']
    $previousCanaries = if ($ring -is [System.Collections.IDictionary]) { $ring['canaryMembers'] }
    if (Update-YurunaPoolRingCanary -Pool $oldPool -HostID $old -NewHostID $replacement) {
        Write-Information "pools.$poolID.canaryRing.canaryMembers: $($previousCanaries -join ', ') -> $($ring['canaryMembers'] -join ', ')" -InformationAction Continue
    }
    $changed = $true
}
$auto = $doc['autoEnrollment']
if (($auto -is [System.Collections.IDictionary]) -and (@($auto['excluded']) -contains $old)) {
    $previousExcluded = @($auto['excluded'])
    $excluded = @($previousExcluded | Where-Object { $_ -ne $old })
    if ($excluded -notcontains $new) { $excluded = @($excluded + $new) }
    Write-Information "autoEnrollment.excluded: $($previousExcluded -join ', ') -> $($excluded -join ', ')" -InformationAction Continue
    $auto['excluded'] = $excluded
    $changed = $true
}
if (-not $changed) { exit $ExitOk }

# --- REGION: Save, commit and push
Write-Information 'The previous pools.yml values are in the configuration store Git history.' -InformationAction Continue
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message "pool: hand over $old to $new" -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }
exit $ExitOk
