<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42fb7715-90fe-4d23-bc04-b69682dd192a
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    A developer toolset for cross-cloud Kubernetes-based applications - Clear resources.

    .DESCRIPTION
    Clear resources for a given configuration.

    .PARAMETER ProjectRoot
    Base folder for the operations.

    .PARAMETER ConfigSubfolder
    Configuration subfolder.

    .PARAMETER LogLevel
    One of Error|Warning|Information|Verbose|Debug. Each level shows
    itself + all higher-priority streams (Error highest). Default 'Error'.

    .INPUTS
    Template files.

    .OUTPUTS
    Helper application output.

    .EXAMPLE
    C:\PS> Remove-DeploymentResource.ps1 website azure
    Clear resources for given configuration.

    .LINK
    Online version: https://yuruna.com
#>

param (
    [string]$ProjectRoot=$null,
    [string]$ConfigSubfolder=$null,
    [ValidateSet('Error','Warning','Information','Verbose','Debug', IgnoreCase = $true)]
    [string]$LogLevel='Error'
)

# --- REGION: Log level
# See https://yuruna.link/42e220c4-0019
Import-Module (Join-Path $PSScriptRoot 'Yuruna.Globalization.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'Yuruna.LogLevel.psm1') -Global -Force
Set-YurunaLogLevel -LogLevel $LogLevel

# --- REGION: Resolve roots
# See https://yuruna.link/42e220c4-0019
$roots = Resolve-YurunaRootSet -ScriptRoot $PSScriptRoot -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder
if (-not $roots) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_36db573bfe1ac885') -WarningAction Continue
    exit 1
}
$yurunaRoot = $roots.YurunaRoot
$ProjectRoot = $roots.ProjectRoot
# --- REGION: Transcript path
# See https://yuruna.link/42e220c4-0019
$transcriptFileName = Resolve-YurunaTranscriptPath
# --- REGION: Import operation modules
Get-Module Yuruna.* | Remove-Module *>&1 | Write-Verbose
$clearModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Clear.psm1"
Import-Module -Name $clearModulePath -Force
Import-Module -Name (Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Result.psm1") -Global -Force

# --- REGION: Run operation
# The harness starts and stops the transcript, so an operation that throws
# still ends it and still reports a result.
$result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -BooleanResult -Operation { Clear-Configuration $ProjectRoot $ConfigSubfolder }

# --- REGION: Completion
if (-Not $result) {
    Write-Output $result
    Write-Output $(Get-Content -Path $transcriptFileName)
    # See https://yuruna.link/42e220c4-0019
    exit 1
}
else {
    Write-Debug "`n-- See transcript with command: Write-Output `$(Get-Content -Path $transcriptFileName)"
}
