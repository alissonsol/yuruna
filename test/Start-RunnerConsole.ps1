<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42c7a8f4-bf09-4cf4-a31f-bb610e8844f5
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS yuruna test runner
.LICENSEURI https://yuruna.link/license
.PROJECTURI https://yuruna.com
.ICONURI
.EXTERNALMODULEDEPENDENCIES
.REQUIREDSCRIPTS
.EXTERNALSCRIPTDEPENDENCIES
.RELEASENOTES
.PRIVATEDATA
#>

#requires -version 7

<#
.SYNOPSIS
    Start the Yuruna test runner.
.DESCRIPTION
    Forwards its arguments to Start-TestRunner.ps1. Running that script in its
    own PowerShell process gives host operations the expected runner command
    line while keeping the runner attached to this console.
.EXAMPLE
    pwsh -NoProfile -File ./Start-RunnerConsole.ps1
#>

$PSNativeCommandUseErrorActionPreference = $false
& ([Environment]::ProcessPath) -NoProfile -File (Join-Path $PSScriptRoot 'Start-TestRunner.ps1') @args
exit $LASTEXITCODE
