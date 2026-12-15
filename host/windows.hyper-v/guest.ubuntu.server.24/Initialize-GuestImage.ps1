<#PSScriptInfo
.VERSION 2026.12.14
.GUID 4207e139-f8d7-47ca-aef7-9b91cc585612
.AUTHOR Alisson Sol et al.
.COPYRIGHT (c) 2019-2026 by Alisson Sol et al.
.TAGS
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
    Downloads the Ubuntu Server 24.04 live-server ISO for autoinstall
    on Windows Hyper-V.
.DESCRIPTION
    Uses the shared server ISO pipeline so each host runs the same
    subiquity installation sequence. See https://yuruna.link/42e220c4-0003.
.PARAMETER daily
    Prefer the rolling daily ISO over the latest stable point release.
    See https://yuruna.link/42e220c4-0003 for release-specific kernel workarounds.
#>

param(
    [switch]$daily
)

# --- REGION: Download the base image
# See https://yuruna.link/42e220c4-0003
$arguments = @{} + $PSBoundParameters
& (Join-Path $PSScriptRoot '../modules/Initialize-UbuntuServerImage.ps1') @arguments -Release '24' -GuestScriptRoot $PSScriptRoot -EnvironmentErrorKey 'host.operator_2542864c23790bce'
exit $LASTEXITCODE
