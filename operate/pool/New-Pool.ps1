<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42509e7a-733b-48f3-a663-0952f4326255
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
    Create or update a pool in the LAN pool configuration repository (pools.yml).
.DESCRIPTION
    Pool administrator CLI. Clones/pulls the WRITABLE configuration repo, upserts a pool entry
    (poolID + poolGuid + displayName + configuredState), validates pools.yml, then
    commits and pushes. An update replaces displayName and configuredState only
    when they are passed, and preserves members and repositories. Set the pool's
    framework and project repositories with Set-PoolRepository.ps1.
    Runners PULL this configuration read-only over HTTP and never write it. Run on the
    proxy (or with a writable -ConfigurationGitUrl) so the push succeeds. See
    docs/pool-storage.md.
.PARAMETER PoolID
    DNS-label-safe pool ID (the immutable Loki/Prometheus label).
.PARAMETER ConfigurationGitUrl
    Writable URL/path of the bare configuration repo. Defaults to pool.configurationRepositoryUrl from
    test.config.yml.
.PARAMETER ConfigurationDir
    Local working clone. Defaults to <runtime>/pool-configuration-admin.
.PARAMETER IfMissing
    Create the pool only when it does not exist yet; leave an existing one
    exactly as it is and exit 0 without a commit. Use this when an existing
    pool meets the caller's needs, as in Invoke-YurunaSetup.ps1 and Start-Syzygy.ps1.
.EXAMPLE
    ./New-Pool.ps1 -PoolID lab -DisplayName 'Lab pool' -ConfigurationGitUrl /var/lib/yuruna/pool-configuration.git
.EXAMPLE
    ./New-Pool.ps1 -PoolID default -IfMissing
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$PoolID,
    [string]$DisplayName = '',
    [ValidateSet('run', 'paused', 'drain')][string]$ConfiguredState = 'run',
    [string]$ConfigurationGitUrl,
    [string]$ConfigurationDir,
    [switch]$IfMissing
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
# -cnotmatch: -notmatch ignores case and admitted 'Pool-A', which is not the
# dns-safe id every consumer of the pool ID expects.
if ($PoolID -cnotmatch '^[a-z0-9][a-z0-9-]{0,62}$') {
    Write-Error (Format-YurunaOperatorMessage -Key 'runner.operator_627006c4c8c7c0a8' -Arguments @{ poolID = "$PoolID" }) -ErrorAction Continue
    exit $ExitFailure
}

# --- REGION: Open the configuration store
# Creating a pool is the one command that may also create the store it writes
# into. Start-Syzygy and Invoke-YurunaSetup.ps1 ensure their pool before any service VM has
# seeded a store, so on a new LabFolder the path names nothing yet and the
# clone alone would fail with a bare `git clone failed (exit 128)`. The store
# is created at exactly the path the caller resolved, never at a parent.
# Read-only pool commands deliberately do NOT seed; see the function's notes.
$resolved = Resolve-YurunaPoolAdminTarget -ConfigurationGitUrl $ConfigurationGitUrl -ConfigurationDir $ConfigurationDir
if (-not [string]::IsNullOrWhiteSpace($resolved.ConfigurationGitUrl)) {
    $seed = Initialize-YurunaPoolConfigurationStorePath -ConfigurationGitUrl $resolved.ConfigurationGitUrl -Confirm:$false
    if (-not $seed.Ok) {
        # A store that is already there (half-created, or one git cannot read) is not
        # reported as missing.
        $failure = if ($seed.Exists) {
            Format-YurunaOperatorMessage -Key 'runner.pool_configuration_store_unusable' -Arguments @{ configurationRepositoryUrl = "$($resolved.ConfigurationGitUrl)"; reason = "$($seed.Reason)" }
        } else {
            Format-YurunaOperatorMessage -Key 'runner.operator_5e931217fd513630' -Arguments @{ configurationRepositoryUrl = "$($resolved.ConfigurationGitUrl)"; reason = "$($seed.Reason)" }
        }
        Write-Error $failure -ErrorAction Continue
        exit $ExitFailure
    }
    if ($seed.Created) { Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_b8e126357db609a2' -Arguments @{ configurationRepositoryUrl = "$($resolved.ConfigurationGitUrl)" }) -InformationAction Continue }
}
$open = Open-YurunaPoolAdminStore -ConfigurationGitUrl $resolved.ConfigurationGitUrl -ConfigurationDir $ConfigurationDir -Confirm:$false
$t = $open.Target
if (-not $open.Ok) { Write-Error $open.Error -ErrorAction Continue; exit $ExitFailure }

# --- REGION: Apply the change
$doc  = Read-YurunaPoolsDoc -ConfigurationDir $t.ConfigurationDir
$pool = Get-YurunaPoolFromDoc -Doc $doc -PoolID $PoolID
if ($pool -and $IfMissing) {
    Write-Information (Format-YurunaOperatorMessage -Key 'runner.operator_a7d432e9c0cf6e77' -Arguments @{ poolID = "$PoolID"; configuredState = "$($pool['configuredState'])" }) -InformationAction Continue
    exit $ExitOk
}
if ($pool) {
    # Defaults apply on creation. An update preserves operator settings unless
    # the caller passes a replacement, which is reported before publishing.
    if ($PSBoundParameters.ContainsKey('DisplayName') -and $pool['displayName'] -cne $DisplayName) {
        Write-Information "pools.$PoolID.displayName: $($pool['displayName']) -> $DisplayName" -InformationAction Continue
        $pool['displayName'] = $DisplayName
    }
    if ($PSBoundParameters.ContainsKey('ConfiguredState') -and $pool['configuredState'] -cne $ConfiguredState) {
        Write-Information "pools.$PoolID.configuredState: $($pool['configuredState']) -> $ConfiguredState" -InformationAction Continue
        $pool['configuredState'] = $ConfiguredState
    }
    $action = 'update'
} else {
    # Mint a stable 42-prefixed pool GUID once, at creation.
    $poolGuid = '42' + ([guid]::NewGuid().ToString()).Substring(2)
    $doc['pools'] = @(@($doc['pools']) + ([ordered]@{
        poolID       = $PoolID
        poolGuid     = $poolGuid
        displayName  = $DisplayName
        members      = @()
        configuredState = $ConfiguredState
    }))
    $action = 'create'
}

# --- REGION: Save, commit and push
$pub = Publish-YurunaPoolDocChange -ConfigurationDir $t.ConfigurationDir -RelPath 'pools.yml' -Doc $doc -SchemaName 'pools.schema.yml' -Message "pool: $action $PoolID" -Confirm:$false
if (-not $pub.Ok) { Write-Error $pub.Error -ErrorAction Continue; exit $ExitFailure }

$storedState = if ($pool -and $pool['configuredState']) { $pool['configuredState'] } else { $ConfiguredState }
Write-Information "Pool '$PoolID' ${action}d (configuredState=$storedState)." -InformationAction Continue
exit $ExitOk
