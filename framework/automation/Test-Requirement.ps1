<#PSScriptInfo
.VERSION 2026.12.18
.GUID 421cce10-e006-4347-9b80-8e0984aa3c10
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
    A developer toolset for cross-cloud Kubernetes-based applications - Test requirements.

    .DESCRIPTION
    Check if machine has all requirements.

    .PARAMETER LogLevel
    One of Error|Warning|Information|Verbose|Debug. Each level shows
    itself + all higher-priority streams (Error highest). Default 'Error'.

    .INPUTS
    None.

    .OUTPUTS
    Requirements verification output.

    .EXAMPLE
    C:\PS> Test-Requirement.ps1
    Check if machine has all requirements.

    .LINK
    Online version: https://yuruna.com
#>

param (
    [ValidateSet('Error','Warning','Information','Verbose','Debug', IgnoreCase = $true)]
    [string]$LogLevel='Error',
    # Report only these tools. An installer passes the set it manages, so a
    # missing cloud CLI it never installs does not bury a real problem.
    [Parameter()][string[]]$Tool,
    # Report problems and exit 0. An installer wants the operator TOLD, not
    # blocked: a package-manager hiccup mid-install should not end the run,
    # but it must not pass unmentioned either.
    [Parameter()][switch]$WarnOnly
)

# --- REGION: Log level
# See https://yuruna.link/42e220c4-0019
Import-Module (Join-Path $PSScriptRoot 'Yuruna.LogLevel.psm1') -Global -Force
Set-YurunaLogLevel -LogLevel $LogLevel

# --- REGION: Resolve roots
# See https://yuruna.link/42e220c4-0019
$yurunaRoot = Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath "../..")
Set-Item -Path Env:yuruna_root -Value $yurunaRoot
Write-Debug "yuruna_root is $yurunaRoot"
# --- REGION: Transcript path
# See https://yuruna.link/42e220c4-0019
$transcriptFileName = Resolve-YurunaTranscriptPath
# --- REGION: Import operation modules
Get-Module Yuruna.* | Remove-Module *>&1 | Write-Verbose
$requirementsModulePath = Join-Path -Path $yurunaRoot -ChildPath "framework/automation/Yuruna.Requirement.psm1"
Import-Module -Name $requirementsModulePath -Force

# --- REGION: Run operation
# `pwsh -File` passes every argument as a STRING, so `-Tool a,b` arrives as one
# element "a,b" rather than two. Every caller of this script is a shell
# installer using -File, so splitting here is what makes the filter work at all
# -- without it the filter matches nothing and the check silently reports on no
# tools, which looks exactly like a clean run.
$toolFilter = @($Tool | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$confirmArgs = @{}
if ($toolFilter.Count) { $confirmArgs['Tool'] = $toolFilter }
# The harness starts and stops the transcript, so a throw still ends it and
# still reports a failure.
$result = Invoke-YurunaEntryPoint -TranscriptFile $transcriptFileName -BooleanResult -Operation { Confirm-RequirementList @confirmArgs }

# --- REGION: Completion
if ($WarnOnly) {
    # One machine-readable line per problem, for a shell installer collecting
    # them into its own end-of-run summary. Formatted from the result's Reason
    # rather than emitted inside Confirm-RequirementList: that function RETURNS
    # a value, so a Write-Output there would join its return instead of
    # reaching the console.
    if (-Not $result) {
        foreach ($line in ("$($result.Reason)" -split "`n")) {
            $text = $line.Trim()
            if ($text) { Write-Output "REQUIREMENT-ISSUE: $text" }
        }
        Write-Output $(Get-Content -Path $transcriptFileName)
    }
    exit 0
}
if (-Not $result) {
    Write-Output $result
    Write-Output $(Get-Content -Path $transcriptFileName)
    # See https://yuruna.link/42e220c4-0019
    exit 1
}
else {
    Write-Debug "`n-- See transcript with command: Write-Output `$(Get-Content -Path $transcriptFileName)"
}
