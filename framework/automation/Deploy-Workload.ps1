<#PSScriptInfo
.VERSION 2026.12.18
.GUID 42a7b68b-0145-4180-9461-1dd7c9bbb69a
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
    Deploy application workloads on Kubernetes.

    .DESCRIPTION
    A workload is an application deployment with one or more components and a workload configuration.
    This script uses Helm to install or update the workloads.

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
    C:\PS> Deploy-Workload.ps1 website localhost
    Deploy the workloads for the website project with Helm.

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

# --- REGION: Check runtime
# See https://yuruna.link/42e220c4-0019
$testRuntimeScript = Join-Path -Path $PSScriptRoot -ChildPath "Test-Runtime.ps1"
$runtimeOutput = @(& $testRuntimeScript -LogLevel $LogLevel)
$runtimeOk = ($runtimeOutput.Count -gt 0) -and ($runtimeOutput[-1] -is [bool]) -and $runtimeOutput[-1]
if (-not $runtimeOk) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_acfdc6c69e5739b9') -WarningAction Continue
    exit 1
}

# --- REGION: Resolve roots
# See https://yuruna.link/42e220c4-0019
$roots = Resolve-YurunaRootSet -ScriptRoot $PSScriptRoot -ProjectRoot $ProjectRoot -ConfigSubfolder $ConfigSubfolder
if (-not $roots) {
    Write-Warning (Format-YurunaOperatorMessage -Key 'automation.operator_19fa10611ea08e8b') -WarningAction Continue
    exit 1
}
$yurunaRoot = $roots.YurunaRoot
$ProjectRoot = $roots.ProjectRoot
# --- REGION: Transcript path
# See https://yuruna.link/42e220c4-0019
$transcriptFileName = Resolve-YurunaTranscriptPath
# --- REGION: Import operation modules
Get-Module Yuruna.* | Remove-Module *>&1 | Write-Verbose
$workloadsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Workload.psm1"
Import-Module -Name $workloadsModulePath -Force

# --- REGION: Run operation
# The harness starts and stops the transcript, so an operation that throws
# still ends it and still reports a result.
$result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -Operation { Publish-WorkloadList $ProjectRoot $ConfigSubfolder }

# --- REGION: Completion
Complete-YurunaRun -Result $result -TranscriptFile $transcriptFileName
