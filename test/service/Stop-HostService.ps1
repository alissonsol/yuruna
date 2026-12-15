<#PSScriptInfo
.VERSION 2026.12.14
.GUID 42a3e685-78ad-4652-bb9e-5eca911727a0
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
    Stop the host service or the Syzygy service started by Start-HostService.ps1.
.DESCRIPTION
    Reads the PID from the service's server.pid and terminates the detached
    serve process: $env:YURUNA_RUNTIME_DIR for the host service,
    $env:YURUNA_RUNTIME_DIR/syzygy-service for the Syzygy service.
.PARAMETER Role
    Host (the default) stops the host service; Syzygy stops the Syzygy
    service that Start-SyzygyService.ps1 started.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateSet('Host', 'Syzygy')][string]$Role = 'Host'
)
$ServiceName = if ($Role -eq 'Syzygy') { 'syzygy-service' } else { 'host-service' }
$ServiceLabel = if ($Role -eq 'Syzygy') { 'Syzygy service' } else { 'host service' }

# --- REGION: Confirm the service operation
# See https://yuruna.link/42e220c4-0008
# Nothing below changes anything, the marker included, unless the stop is confirmed.
if (-not $PSCmdlet.ShouldProcess($ServiceLabel, "Stop the $ServiceLabel and remove its marker")) { return }

# --- REGION: Initialize service runtime
# See https://yuruna.link/42fffc2c-000b
# See https://yuruna.link/42162449-0004
Import-Module (Join-Path $PSScriptRoot '../modules/Test.LogLevel.psm1') -Global -Force -DisableNameChecking
Use-LogLevelFromEnv
Import-Module (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath "modules" -AdditionalChildPath "Test.YurunaDirectory.psm1") -Force
$null = Initialize-YurunaRuntimeDir
$StateDir = if ($Role -eq 'Syzygy') { Join-Path $env:YURUNA_RUNTIME_DIR 'syzygy-service' } else { $env:YURUNA_RUNTIME_DIR }
$PidFile = Join-Path $StateDir "server.pid"

# --- REGION: Clear the service marker
# A marker outliving the service it describes is worse than none: it reads as
# authoritative, and a caller sends its whole timeout to an address nothing is
# listening on.
$ServiceMarkerFile = Join-Path $StateDir "$ServiceName.json"
Remove-Item -LiteralPath $ServiceMarkerFile -Force -ErrorAction SilentlyContinue

# --- REGION: Stop the service process
Stop-YurunaPidFileService -PidFile $PidFile -ServiceName $ServiceLabel -Confirm:$false
