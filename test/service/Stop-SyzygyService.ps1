<#PSScriptInfo
.VERSION 2026.12.13
.GUID 424172ec-4eb5-4f43-940c-db4e56e38739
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
    Stop the Syzygy service started by Start-SyzygyService.ps1.
.DESCRIPTION
    Runs Stop-HostService.ps1 -Role Syzygy, which reads the PID from
    <runtime>/syzygy-service/server.pid, ends the detached serve process and
    removes the service marker. A host service on the same host keeps running.
#>

[CmdletBinding(SupportsShouldProcess)]
param()

# --- REGION: Dispatch the service operation
& (Join-Path $PSScriptRoot 'Stop-HostService.ps1') -Role Syzygy @PSBoundParameters
