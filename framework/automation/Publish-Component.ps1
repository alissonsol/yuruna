<#PSScriptInfo
.VERSION 2026.12.18
.GUID 422b5978-3d42-4072-9818-eeacacbe29ad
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
    Build and publish the components of a Kubernetes application.

    .DESCRIPTION
    A component is part of an application.
    A container runs an application in an isolated environment.
    A container image supplies the files for the container.
    This script builds an image for each component and sends the image to a registry.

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
    C:\PS> Publish-Component.ps1 website localhost
    Send the container images for the website project to the registry.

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
    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_d040472089a90429') -WarningAction Continue
    exit 1
}
$yurunaRoot = $roots.YurunaRoot
$ProjectRoot = $roots.ProjectRoot
# --- REGION: Transcript path
# See https://yuruna.link/42e220c4-0019
$transcriptFileName = Resolve-YurunaTranscriptPath
# --- REGION: Import operation modules
Get-Module Yuruna.* | Remove-Module *>&1 | Write-Verbose
$componentsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Component.psm1"
Import-Module -Name $componentsModulePath -Force

# --- REGION: Run operation
# The harness starts and stops the transcript, so an operation that throws
# still ends it and still reports a result.
$result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -Operation { Publish-ComponentList $ProjectRoot $ConfigSubfolder }

# --- REGION: Completion
Complete-YurunaRun -Result $result -TranscriptFile $transcriptFileName
