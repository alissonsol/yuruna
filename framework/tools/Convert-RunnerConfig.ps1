<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42f97555-078b-4a8e-8eef-1fac4bd333c4
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna config migration naming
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
    Convert a test.config.yml from the retired key names to the current ones.
.DESCRIPTION
    The script changes the key names in the table in
    framework/runner/modules/Test.ConfigNaming.psm1. It converts minutes
    and hours to seconds. It moves the two keys for automatic repair
    into the `automaticRepair` block. These changes keep the values
    that the operator set.

    The previous managed copy is kept under config/previous/test.config.yml/.
    An operator-selected path keeps previous copies beside it in <path>.previous/.

    Re-running is safe: a config that carries no retired key is reported as
    already converted and left untouched (nothing is written, no backup is
    taken). Registered obsolete comments can restore a replacement whose value
    is blank. Duplicate forms with matching values are reconciled; conflicting
    populated values stop before any file changes. Existing migration backups
    are preserved with an additional unique backup for each changed input.
.PARAMETER ConfigPath
    test.config.yml to convert. Default: config/current/test.config.yml in this checkout.
.PARAMETER WhatIf
    Report what would change without writing.
.EXAMPLE
    pwsh framework/tools/Convert-RunnerConfig.ps1
.EXAMPLE
    pwsh framework/tools/Convert-RunnerConfig.ps1 -ConfigPath /path/to/test.config.yml -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
Import-Module (Join-Path $RepoRoot 'framework/automation/Yuruna.Configuration.psm1') -DisableNameChecking
$ConfigPath = Get-YurunaConfigPath -ID test-config -RepoRoot $RepoRoot -Path $ConfigPath

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Write-Error "Config not found: $ConfigPath"
    exit 2
}

$modulesDir = Join-Path $RepoRoot 'framework/runner/modules'
Import-Module (Join-Path $modulesDir 'Test.ConfigNaming.psm1') -Force -DisableNameChecking
# ConvertTo-SortedConfig gives the migrated file the same alphabetical shape the
# runner's template reconciliation writes, so the first cycle after a migration
# does not rewrite the file again just to reorder it.
Import-Module (Join-Path $modulesDir 'Test.TemplateReconciliation.psm1') -Force -DisableNameChecking

if (-not (Get-Module -ListAvailable powershell-yaml)) {
    Write-Error "powershell-yaml is not installed. Install-Module powershell-yaml -Scope CurrentUser"
    exit 2
}
Import-Module powershell-yaml -DisableNameChecking

# Hold the same lock across read, conversion, and write so a concurrent edit
# can neither be replaced silently nor escape the retained previous version.
$cmdlet = $PSCmdlet
$exitCode = Use-YurunaConfigLock -ID test-config -RepoRoot $RepoRoot -Path $ConfigPath -RequireLock -Action {
    $document = Get-YurunaConfigDocument -ID test-config -RepoRoot $RepoRoot -Path $ConfigPath -NoCache
    $rawText = $document.Text
    $config = $document.Content
    $migration = ConvertTo-ConfigNamingMigration -Config $config -ObsoleteEntry (Get-ObsoleteConfigEntry -Text $rawText)
    if ($migration.Changes.Count -eq 0) {
        Write-Information "$ConfigPath already uses the current key names -- nothing to convert." -InformationAction Continue
        return 0
    }
    $changes = @($migration.Changes | ForEach-Object {
        $suffix = if ($_.Factor -ne 1) { " (value x $($_.Factor))" } else { '' }
        "  $($_.Old) -> $($_.New)$suffix"
    })

    Write-Information "Converting $ConfigPath ($($changes.Count) key(s)):" -InformationAction Continue
    foreach ($c in $changes) { Write-Information $c -InformationAction Continue }

    $sorted = ConvertTo-SortedConfig $migration.Config
    $newYaml = $sorted | ConvertTo-Yaml
    $obsoleteText = Format-ObsoleteConfigEntry -ObsoleteEntry $migration.Obsolete
    if ($obsoleteText) { $newYaml = $newYaml.TrimEnd() + "`n`n" + $obsoleteText + "`n" }

    if (-not $cmdlet.ShouldProcess($ConfigPath, "Rewrite with current key names and preserve a migration backup")) {
        Write-Information "-WhatIf: nothing written." -InformationAction Continue
        return 0
    }

    try {
        $write = Set-YurunaConfigDocument -ID test-config -RepoRoot $RepoRoot -Path $ConfigPath `
            -Text $newYaml -Writer 'config-naming' -ExpectedRevision $document.Revision `
            -ReportMigration $migration.Changes -Confirm:$false
    } catch {
        if ($_.Exception.Message -notlike 'config-write-failed:*') { throw }
        Write-Error (Format-YurunaOperatorMessage -Key 'exceptions.config_naming_save_failed' -Arguments @{ configPath = $ConfigPath })
        return 1
    }
    Write-Information "Wrote $ConfigPath (previous file kept as $($write.PreviousPath))." -InformationAction Continue
    return 0
}
exit $exitCode
