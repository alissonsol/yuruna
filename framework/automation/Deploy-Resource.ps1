<#PSScriptInfo
.VERSION 2026.12.18
.GUID 429746c7-cf5b-4f84-8ccd-0d7f99927afa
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
    Deploy the resources for a Kubernetes application.

    .DESCRIPTION
    A deployment resource is infrastructure that a project includes in its configuration.
    This script uses OpenTofu to prepare the resources.
    Components read the results from resources.output.yml.

    .PARAMETER ProjectRoot
    Base folder for the operations.

    .PARAMETER ConfigSubfolder
    Configuration subfolder.

    .PARAMETER LogLevel
    The log level can be Error, Warning, Information, Verbose or Debug.
    Each level includes the messages at all higher levels.
    Error is the highest level and the default.

    .INPUTS
    Template files.

    .OUTPUTS
    Helper application output.

    .EXAMPLE
    C:\PS> Deploy-Resource.ps1 website localhost
    Deploy the resources for the website project with OpenTofu.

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
$resourcesModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Resource.psm1"
Import-Module -Name $resourcesModulePath -Force

# --- REGION: Run operation
# The harness starts and stops the transcript, so an operation that throws
# still ends it and still reports a result.
$result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -Operation { Publish-ResourceList $ProjectRoot $ConfigSubfolder }

# --- REGION: Completion
Complete-YurunaRun -Result $result -TranscriptFile $transcriptFileName
